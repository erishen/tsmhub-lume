// mcp-sandbox —— 独立 Docker 沙箱执行服务（MCP over HTTP，JSON-RPC 2.0）
//
// 从 tsm-hub internal/proxy/sandbox.go 移植全部安全参数（零第三方依赖）：
//   --rm / --cap-drop ALL / no-new-privileges / --network none / --read-only /
//   --tmpfs /tmp:rw,size=128m,exec / --memory / --cpus / --pids-limit / nofile /
//   超时 kill + docker rm -f 清理 / stdout+stderr 分别截断。
//
// 唯一改动：代码通过 stdin 注入（docker run -i + sh -c 'cat > /tmp/code && ...'），
// 而非宿主 bind mount——因为 daemon 在服务容器外解析挂载路径，bind mount 会失效。
//
// 端点：POST /mcp  （Content-Type: application/json）
//   initialize / notifications/initialized / tools/list / tools/call
// 工具名与 schema 与 tsm-hub 完全一致：execute_code(language, code, timeout?)
// 返回：{"jsonrpc":"2.0","id":N,"result":{"content":[{"type":"text","text":"..."}]}}
// 业务错误也放 text 里并以 "error: " 开头（对齐 tsm-hub execTool 语义）。
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

type sandboxLang struct{ image, command, filename string }

var languages = map[string]sandboxLang{
	"python":     {"python:3.11-slim", "python3 /tmp/code.py", "code.py"},
	"javascript": {"node:20-slim", "node /tmp/code.js", "code.js"},
	"shell":      {"alpine:3.19", "sh /tmp/code.sh", "code.sh"},
	"java":       {"eclipse-temurin:17-jdk", "java /tmp/Main.java", "Main.java"},
	"go":         {"golang:1.22-alpine", "env GOPATH=/tmp/gopath GOCACHE=/tmp/gocache go run /tmp/code.go", "code.go"},
	"rust":       {"rust:1.75-alpine", "rustc /tmp/code.rs -o /tmp/code && /tmp/code", "code.rs"},
	"c":          {"sandbox-gcc:alpine", "gcc /tmp/code.c -o /tmp/code && /tmp/code", "code.c"},
	"cpp":        {"sandbox-gcc:alpine", "g++ /tmp/code.cpp -o /tmp/code && /tmp/code", "code.cpp"},
}

func normalizeLang(s string) string {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", "py", "python3":
		return "python"
	case "js", "node", "nodejs":
		return "javascript"
	case "sh", "bash", "zsh":
		return "shell"
	case "c++", "cxx", "cplusplus":
		return "cpp"
	case "rs":
		return "rust"
	}
	return strings.ToLower(strings.TrimSpace(s))
}

type limitedBuffer struct {
	buf bytes.Buffer
	max int
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	room := b.max - b.buf.Len()
	if room <= 0 {
		return len(p), nil
	}
	if len(p) > room {
		b.buf.Write(p[:room])
		b.buf.WriteString("\n...[输出超过限制，已截断]")
		return len(p), nil
	}
	return b.buf.Write(p)
}

func envInt(name string, def int) int {
	if v := os.Getenv(name); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			return n
		}
	}
	return def
}

func envFloat(name string, def float64) float64 {
	if v := os.Getenv(name); v != "" {
		if f, err := strconv.ParseFloat(v, 64); err == nil && f > 0 {
			return f
		}
	}
	return def
}

// execute 复刻 tsm-hub sandbox.go:123-240 的安全约束；代码用 stdin 注入。
func execute(language, code string, timeoutSec int) (string, error) {
	sb, ok := languages[normalizeLang(language)]
	if !ok {
		return "", fmt.Errorf("不支持的语言 %q（支持：python/javascript/shell/java/go/rust/c/cpp）", language)
	}
	if strings.TrimSpace(code) == "" {
		return "", fmt.Errorf("missing 'code'")
	}
	memMB := envInt("SANDBOX_MEMORY_MB", 512)
	cpus := envFloat("SANDBOX_CPUS", 1)
	maxOutKB := envInt("SANDBOX_MAX_OUTPUT_KB", 100)
	if timeoutSec <= 0 || timeoutSec > 300 {
		timeoutSec = envInt("SANDBOX_TIMEOUT_SECONDS", 30)
	}

	name := fmt.Sprintf("llm-sb-%d", time.Now().UnixNano())
	// stdin 写代码到 /tmp/<filename> 后 chmod 0444（对齐原 :ro 语义）
	inner := fmt.Sprintf("cat > /tmp/%s && chmod 0444 /tmp/%s && %s", sb.filename, sb.filename, sb.command)
	args := []string{
		"run", "--rm", "--name", name,
		"--cap-drop", "ALL",
		"--security-opt", "no-new-privileges",
		"--network", "none",
		"--read-only",
		"--memory", fmt.Sprintf("%dm", memMB),
		"--cpus", fmt.Sprintf("%v", cpus),
		"--pids-limit", "100",
		"--ulimit", "nofile=64:64",
		"--tmpfs", "/tmp:rw,size=128m,exec",
		"--stop-timeout", fmt.Sprintf("%d", min(timeoutSec, 10)),
		"-i", sb.image, "sh", "-c", inner,
	}

	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutSec)*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "docker", args...)
	cmd.Stdin = strings.NewReader(code)
	var outBuf, errBuf limitedBuffer
	outBuf.max, errBuf.max = maxOutKB*1024, maxOutKB*1024
	cmd.Stdout, cmd.Stderr = &outBuf, &errBuf

	started := time.Now()
	err := cmd.Run()
	duration := time.Since(started)
	timedOut := ctx.Err() == context.DeadlineExceeded
	if timedOut {
		cctx, cc := context.WithTimeout(context.Background(), 5*time.Second)
		_ = exec.CommandContext(cctx, "docker", "rm", "-f", name).Run()
		cc()
	}
	exitCode := 0
	if ee, ok := err.(*exec.ExitError); ok {
		exitCode = ee.ExitCode()
	} else if err != nil && !timedOut {
		return "", fmt.Errorf("docker exec failed: %v", err)
	}

	var b strings.Builder
	if outBuf.buf.Len() > 0 {
		fmt.Fprintf(&b, "[stdout]\n%s\n", outBuf.buf.String())
	}
	if errBuf.buf.Len() > 0 {
		fmt.Fprintf(&b, "[stderr]\n%s\n", errBuf.buf.String())
	}
	if timedOut {
		fmt.Fprintf(&b, "[执行超时（%ds），已强制终止容器]\n", timeoutSec)
	} else {
		fmt.Fprintf(&b, "[exit=%d, %s]\n", exitCode, duration.Round(time.Millisecond))
	}
	return b.String(), nil
}

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params"`
}

type toolDef struct {
	Name        string      `json:"name"`
	Description string      `json:"description"`
	InputSchema inputSchema `json:"inputSchema"`
}

type inputSchema struct {
	Type       string                 `json:"type"`
	Properties map[string]interface{} `json:"properties"`
	Required   []string               `json:"required"`
}

func main() {
	addr := os.Getenv("SANDBOX_ADDR")
	if addr == "" {
		addr = ":8000"
	}
	if _, err := exec.LookPath("docker"); err != nil {
		log.Fatalf("docker CLI not found: %v", err)
	}

	tool := toolDef{
		Name:        "execute_code",
		Description: "在 Docker 沙箱中执行代码（python/javascript/shell/java/go/rust/c/cpp）。沙箱禁网络、只读根文件系统、限制内存/CPU/超时，执行完容器自动销毁。",
		InputSchema: inputSchema{
			Type: "object",
			Properties: map[string]interface{}{
				"language": map[string]interface{}{"type": "string", "description": "语言"},
				"code":     map[string]interface{}{"type": "string", "description": "代码"},
				"timeout":  map[string]interface{}{"type": "number", "description": "超时秒（1-300）"},
			},
			Required: []string{"language", "code"},
		},
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/mcp", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		var req rpcRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		id := req.ID
		if len(id) == 0 {
			id = json.RawMessage("null")
		}
		var result interface{}
		switch req.Method {
		case "initialize":
			result = map[string]interface{}{
				"protocolVersion": "2025-06-18",
				"capabilities":    map[string]interface{}{"tools": map[string]interface{}{}},
				"serverInfo":      map[string]interface{}{"name": "mcp-sandbox", "version": "1.0"},
			}
		case "notifications/initialized":
			// 通知无响应体：直接返回 202，不写 JSON-RPC
			w.WriteHeader(http.StatusAccepted)
			return
		case "tools/list":
			result = map[string]interface{}{"tools": []toolDef{tool}}
		case "tools/call":
			var p struct {
				Name      string                 `json:"name"`
				Arguments map[string]interface{} `json:"arguments"`
			}
			_ = json.Unmarshal(req.Params, &p)
			text := ""
			if p.Name != "execute_code" {
				text = "error: unknown tool " + p.Name
			} else {
				lang, _ := p.Arguments["language"].(string)
				code, _ := p.Arguments["code"].(string)
				timeout := 0
				if t, ok := p.Arguments["timeout"]; ok {
					switch v := t.(type) {
					case float64:
						timeout = int(v)
					case string:
						timeout, _ = strconv.Atoi(v)
					}
				}
				out, err := execute(lang, code, timeout)
				if err != nil {
					text = "error: " + err.Error()
				} else {
					text = out
				}
			}
			result = map[string]interface{}{
				"content": []map[string]interface{}{{"type": "text", "text": text}},
			}
		default:
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]interface{}{
				"jsonrpc": "2.0", "id": id,
				"error": map[string]interface{}{"code": -32601, "message": "method not found"},
			})
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"jsonrpc": "2.0", "id": id, "result": result,
		})
	})
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	})

	log.Printf("mcp-sandbox listening on %s", addr)
	srv := &http.Server{Addr: addr, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	log.Fatal(srv.ListenAndServe())
}

var _ = sort.Strings
var _ = sync.Mutex{}
