package main

import "testing"

func imgs() map[string]bool { return map[string]bool{"alpine:3.19": true} }

func body(hc string) string {
	return `{"Image":"alpine:3.19","HostConfig":` + hc + `}`
}

func TestValidateCreate(t *testing.T) {
	valid := `{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"AutoRemove":true,"Memory":536870912,"NanoCpus":1000000000,"PidsLimit":100,"Tmpfs":{"/tmp":"rw,size=128m,exec"}}`
	cases := []struct {
		name   string
		body   string
		cname  string
		images map[string]bool
		ok     bool
	}{
		{"valid", body(valid), "llm-sb-1", imgs(), true},
		{"name", body(valid), "evil", imgs(), false},
		{"image", body(valid), "llm-sb-1", map[string]bool{"nginx:alpine": true}, false},
		{"binds", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"Binds":["/:/host"]}`), "llm-sb-1", imgs(), false},
		{"mounts", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"Mounts":[{"Type":"bind","Source":"/","Target":"/host"}]}`), "llm-sb-1", imgs(), false},
		{"privileged", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"Privileged":true}`), "llm-sb-1", imgs(), false},
		{"devices", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"Devices":[{"PathOnHost":"/dev/sda"}]}`), "llm-sb-1", imgs(), false},
		{"capadd", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"CapAdd":["SYS_ADMIN"]}`), "llm-sb-1", imgs(), false},
		{"network", body(`{"ReadonlyRootfs":true,"NetworkMode":"bridge","SecurityOpt":["no-new-privileges"]}`), "llm-sb-1", imgs(), false},
		{"readonly", body(`{"ReadonlyRootfs":false,"NetworkMode":"none","SecurityOpt":["no-new-privileges"]}`), "llm-sb-1", imgs(), false},
		{"seccomp", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["seccomp=unconfined","no-new-privileges"]}`), "llm-sb-1", imgs(), false},
		{"tmpfs-etc", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"Tmpfs":{"/etc":"rw"}}`), "llm-sb-1", imgs(), false},
		{"volumesfrom", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"VolumesFrom":["other"]}`), "llm-sb-1", imgs(), false},
		{"host-pid", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"PidMode":"host"}`), "llm-sb-1", imgs(), false},
		{"no-memory", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"NanoCpus":1000000000,"PidsLimit":100}`), "llm-sb-1", imgs(), false},
		{"huge-memory", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"Memory":4294967296,"NanoCpus":1000000000,"PidsLimit":100}`), "llm-sb-1", imgs(), false},
		{"huge-cpu", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"Memory":536870912,"NanoCpus":4000000000,"PidsLimit":100}`), "llm-sb-1", imgs(), false},
		{"huge-pids", body(`{"ReadonlyRootfs":true,"NetworkMode":"none","SecurityOpt":["no-new-privileges"],"Memory":536870912,"NanoCpus":1000000000,"PidsLimit":1000}`), "llm-sb-1", imgs(), false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			err := validateCreate([]byte(c.body), c.cname, c.images)
			if (err == nil) != c.ok {
				t.Fatalf("ok=%v err=%v", c.ok, err)
			}
		})
	}
}
