// sandbox-proxy —— 只放行 mcp-sandbox 所需 Docker API 的过滤器。
//
// 直接暴露 /var/run/docker.sock 等价于宿主 root：拿到 socket 的进程可以
// POST /containers/create 带 HostConfig.Binds 挂载宿主目录。这个代理在转发前
// 解析 create 请求体，拒绝 Binds / Mounts / Privileged / Devices / CapAdd /
// host 命名空间 / 非 none 网络，并要求镜像和容器名在白名单内。
//
// 每个客户端连接只处理一个 HTTP 请求（强制 Connection: close），避免在同一
// 连接上流水线第二个未校验的 create；attach 需要的 101 升级则退化为原始字节
// 双向转发。
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

const dockerSocket = "/var/run/docker.sock"

var defaultImages = []string{
	"python:3.11-slim", "node:20-slim", "alpine:3.19",
	"eclipse-temurin:17-jdk", "golang:1.22-alpine", "rust:1.75-alpine",
	"sandbox-gcc:alpine",
}

func allowedImages() map[string]bool {
	raw := strings.TrimSpace(os.Getenv("ALLOWED_IMAGES"))
	if raw == "" {
		raw = strings.Join(defaultImages, ",")
	}
	out := map[string]bool{}
	for _, s := range strings.Split(raw, ",") {
		if s = strings.TrimSpace(s); s != "" {
			out[s] = true
		}
	}
	return out
}

func normalizePath(p string) string {
	p = strings.TrimPrefix(p, "/")
	if strings.HasPrefix(p, "v1.") {
		if i := strings.IndexByte(p, '/'); i >= 0 {
			return "/" + p[i+1:]
		}
		return "/"
	}
	return "/" + p
}

func allowedRoute(method, path string) bool {
	switch {
	case method == "GET" && (path == "/_ping" || path == "/version" || path == "/info"):
		return true
	case method == "GET" && strings.HasPrefix(path, "/images/") && strings.HasSuffix(path, "/json"):
		return true
	case method == "POST" && path == "/images/create":
		return true
	case method == "POST" && path == "/containers/create":
		return true
	case method == "GET" && strings.HasPrefix(path, "/containers/") && strings.HasSuffix(path, "/json"):
		return true
	case method == "POST" && strings.HasPrefix(path, "/containers/"):
		act := path[strings.LastIndex(path, "/")+1:]
		switch act {
		case "start", "wait", "attach", "resize":
			return true
		}
		return false
	case method == "DELETE" && strings.HasPrefix(path, "/containers/"):
		return true
	}
	return false
}

type createReq struct {
	Image      string         `json:"Image"`
	HostConfig map[string]any `json:"HostConfig"`
}

func asStrings(v any) []string {
	arr, ok := v.([]any)
	if !ok {
		return nil
	}
	out := make([]string, 0, len(arr))
	for _, x := range arr {
		if s, ok := x.(string); ok && s != "" {
			out = append(out, s)
		}
	}
	return out
}

func sliceLen(v any) int {
	if arr, ok := v.([]any); ok {
		return len(arr)
	}
	return 0
}

func asBool(v any) bool { b, _ := v.(bool); return b }

func asInt64(v any) (int64, bool) {
	switch n := v.(type) {
	case float64:
		return int64(n), true
	case int64:
		return n, true
	}
	return 0, false
}
func asString(v any) string {
	s, _ := v.(string)
	return s
}

func validateCreate(body []byte, name string, images map[string]bool) error {
	if !strings.HasPrefix(name, "llm-sb-") {
		return fmt.Errorf("container name must start with llm-sb-")
	}
	var r createReq
	if err := json.Unmarshal(body, &r); err != nil {
		return fmt.Errorf("invalid create body: %w", err)
	}
	if !images[r.Image] {
		return fmt.Errorf("image %q is not allowlisted", r.Image)
	}
	hc := r.HostConfig
	if hc == nil {
		return fmt.Errorf("missing HostConfig")
	}
	if sliceLen(hc["Binds"]) > 0 || sliceLen(hc["Mounts"]) > 0 {
		return fmt.Errorf("host mounts are forbidden")
	}
	if asBool(hc["Privileged"]) {
		return fmt.Errorf("privileged is forbidden")
	}
	if sliceLen(hc["Devices"]) > 0 {
		return fmt.Errorf("devices are forbidden")
	}
	if sliceLen(hc["DeviceRequests"]) > 0 {
		return fmt.Errorf("device requests are forbidden")
	}
	if sliceLen(hc["VolumesFrom"]) > 0 {
		return fmt.Errorf("volumes_from is forbidden")
	}
	if sliceLen(hc["CapAdd"]) > 0 {
		return fmt.Errorf("cap_add is forbidden")
	}
	if tmpfs, ok := hc["Tmpfs"].(map[string]any); ok {
		for path := range tmpfs {
			if !strings.HasPrefix(path, "/tmp") {
				return fmt.Errorf("tmpfs path %q is forbidden", path)
			}
		}
	}
	if rp, ok := hc["RestartPolicy"].(map[string]any); ok && asString(rp["Name"]) != "" && asString(rp["Name"]) != "no" {
		return fmt.Errorf("restart policy is forbidden")
	}
	if v, ok := hc["AutoRemove"].(bool); ok && !v {
		return fmt.Errorf("auto_remove is required")
	}
	// 资源上限防止被拿下的 sandbox 用合法参数起大量大容器拖垮宿主。
	if mem, ok := asInt64(hc["Memory"]); !ok || mem <= 0 || mem > 2<<30 {
		return fmt.Errorf("memory limit must be between 1 and 2048 MiB")
	}
	if nano, ok := asInt64(hc["NanoCpus"]); !ok || nano <= 0 || nano > 2_000_000_000 {
		return fmt.Errorf("cpu limit must be between 1m and 2 cores")
	}
	if pids, ok := asInt64(hc["PidsLimit"]); !ok || pids <= 0 || pids > 256 {
		return fmt.Errorf("pids limit must be between 1 and 256")
	}
	if !asBool(hc["ReadonlyRootfs"]) {
		return fmt.Errorf("readonly rootfs is required")
	}
	if n := asString(hc["NetworkMode"]); n != "none" {
		return fmt.Errorf("network mode %q is forbidden (want none)", n)
	}
	for _, k := range []string{"PidMode", "IpcMode", "UTSMode", "UsernsMode", "CgroupnsMode"} {
		if asString(hc[k]) == "host" {
			return fmt.Errorf("%s=host is forbidden", k)
		}
	}
	sec := asStrings(hc["SecurityOpt"])
	found := false
	for _, s := range sec {
		if strings.HasPrefix(s, "no-new-privileges") {
			found = true
			continue
		}
		return fmt.Errorf("security_opt %q is forbidden", s)
	}
	if !found {
		return fmt.Errorf("no-new-privileges is required")
	}
	return nil
}

func writeDeny(w io.Writer, msg string) {
	b, _ := json.Marshal(map[string]string{"message": msg})
	fmt.Fprintf(w, "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(b), b)
}

func main() {
	p := &proxy{images: allowedImages(), allowed: map[string]bool{}}
	addr := os.Getenv("PROXY_ADDR")
	if addr == "" {
		addr = ":2375"
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		log.Fatalf("listen %s: %v", addr, err)
	}
	log.Printf("sandbox-proxy listening on %s, %d images allowed", addr, len(p.images))
	for {
		conn, err := ln.Accept()
		if err != nil {
			log.Printf("accept: %v", err)
			continue
		}
		go p.handle(conn)
	}
}

type proxy struct {
	images  map[string]bool
	mu      sync.Mutex
	allowed map[string]bool // create 返回的容器 ID/name，只允许操作自己创建的容器
}

func (p *proxy) allow(keys ...string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.allowed) > 1024 {
		// 一次性容器会不断累积 ID；超过上限就丢弃旧表，代理重启语义一致。
		p.allowed = map[string]bool{}
	}
	for _, k := range keys {
		if k != "" {
			p.allowed[k] = true
		}
	}
}

func (p *proxy) canTouch(id string) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.allowed[id]
}

func (p *proxy) handle(conn net.Conn) {
	defer conn.Close()
	br := bufio.NewReader(conn)
	req, err := http.ReadRequest(br)
	if err != nil {
		return
	}
	defer req.Body.Close()

	path := normalizePath(req.URL.Path)
	if !allowedRoute(req.Method, path) {
		writeDeny(conn, "endpoint not allowed: "+req.Method+" "+path)
		return
	}
	if strings.HasPrefix(path, "/containers/") {
		id := strings.SplitN(strings.TrimPrefix(path, "/containers/"), "/", 2)[0]
		if id != "create" && id != "json" && !p.canTouch(id) && !strings.HasPrefix(id, "llm-sb-") {
			writeDeny(conn, "container not created by sandbox-proxy")
			return
		}
	}
	if req.Method == "POST" && path == "/images/create" {
		img := req.URL.Query().Get("fromImage")
		if tag := req.URL.Query().Get("tag"); tag != "" {
			img += ":" + tag
		}
		img = strings.TrimPrefix(img, "docker.io/library/")
		if !p.images[img] {
			writeDeny(conn, "image pull not allowlisted: "+img)
			return
		}
	}
	var body []byte
	if req.Method == "POST" && path == "/containers/create" {
		body, err = io.ReadAll(io.LimitReader(req.Body, 4<<20))
		if err != nil {
			writeDeny(conn, "cannot read create body")
			return
		}
		if err := validateCreate(body, req.URL.Query().Get("name"), p.images); err != nil {
			log.Printf("rejected create: %v", err)
			writeDeny(conn, err.Error())
			return
		}
		req.Body = io.NopCloser(bytes.NewReader(body))
		req.ContentLength = int64(len(body))
		req.Header.Set("Content-Length", fmt.Sprint(len(body)))
		req.TransferEncoding = nil
	}

	up, err := net.DialTimeout("unix", dockerSocket, 10*time.Second)
	if err != nil {
		fmt.Fprint(conn, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
		return
	}
	defer up.Close()
	connHeader := "close"
	if path[strings.LastIndex(path, "/")+1:] == "attach" {
		connHeader = "Upgrade"
	} else if path == "/containers/create" {
		connHeader = ""
	}
	if err := writeRequest(up, req, body, connHeader); err != nil {
		log.Printf("write request: %v", err)
		return
	}
	if req.Method == "POST" && path == "/containers/create" {
		// create 的响应很小，解析出 Id 并登记；之后 start/attach/wait/rm
		// 只允许碰这些容器，防止 mcp-sandbox 被拿下后 attach 到 tsmhub-lume。
		upReader := bufio.NewReader(up)
		resp, err := http.ReadResponse(upReader, req)
		if err != nil {
			log.Printf("read create response: %v", err)
			return
		}
		defer resp.Body.Close()
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
		var out struct {
			Id string `json:"Id"`
		}
		_ = json.Unmarshal(body, &out)
		p.allow(out.Id, req.URL.Query().Get("name"))
		resp.Body = io.NopCloser(bytes.NewReader(body))
		resp.ContentLength = int64(len(body))
		resp.TransferEncoding = nil
		resp.Header.Del("Transfer-Encoding")
		resp.Header.Set("Content-Length", fmt.Sprint(len(body)))
		resp.Close = true
		resp.Header.Set("Connection", "close")
		_ = resp.Write(conn)
		return
	}

	// 只有 attach 需要把客户端后续字节（stdin）送进容器；其它请求
	// 只读响应，避免同一条连接上再夹带一个未校验的 create。
	if path[strings.LastIndex(path, "/")+1:] == "attach" {
		go func() {
			_, _ = io.Copy(up, br)
			if uc, ok := up.(*net.UnixConn); ok {
				_ = uc.CloseWrite()
			}
		}()
	}
	_, _ = io.Copy(conn, up)
}

func writeRequest(w io.Writer, req *http.Request, body []byte, connHeader string) error {
	var b bytes.Buffer
	fmt.Fprintf(&b, "%s %s HTTP/1.1\r\n", req.Method, req.URL.RequestURI())
	host := req.Host
	if host == "" {
		host = "docker"
	}
	fmt.Fprintf(&b, "Host: %s\r\n", host)
	for k, vv := range req.Header {
		switch http.CanonicalHeaderKey(k) {
		case "Host", "Content-Length", "Transfer-Encoding", "Proxy-Connection", "Connection":
			continue
		}
		for _, v := range vv {
			fmt.Fprintf(&b, "%s: %s\r\n", k, v)
		}
	}
	if len(body) > 0 || req.Method == "POST" {
		fmt.Fprintf(&b, "Content-Length: %d\r\n", len(body))
	}
	if connHeader != "" {
		fmt.Fprintf(&b, "Connection: %s\r\n", connHeader)
	}
	b.WriteString("\r\n")
	b.Write(body)
	_, err := w.Write(b.Bytes())
	return err
}
