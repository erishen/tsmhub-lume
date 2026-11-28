#!/usr/bin/env python3
"""把 tsm-hub data/config.json 的 providers/routes 转成 Lume 数据模块。

用法：python3 scripts/import_routes.py <tsm-hub-config.json> <out.lume>
生成 src/routes_data.lume（export func providers()/routes()），供 src/router.lume 使用。

注意：api_key 只写 env: 引用（如 TSM_HUB_KEY_KIMI），绝不把明文密钥写进产物。
"""
import json
import sys


def q(s):
    return '"' + str(s).replace('\\', '\\\\').replace('"', '\\"') + '"'


def main():
    src, out = sys.argv[1], sys.argv[2]
    with open(src) as f:
        cfg = json.load(f)

    providers = {}
    for p in cfg.get('providers', []):
        providers[p['id']] = {
            'base': p.get('base_url', ''),
            'key_env': (p.get('api_key', '').replace('env:', '')
                        if str(p.get('api_key', '')).startswith('env:') else ''),
            'enabled': bool(p.get('enabled', False)),
        }

    routes = []
    for r in cfg.get('routes', []):
        targets = []
        for t in r.get('targets', []):
            targets.append((t.get('provider_id', ''), t.get('model', ''),
                            int(t.get('weight', 0)), int(t.get('priority', 100))))
        routes.append((r.get('model', ''), r.get('strategy', 'failover'),
                       r.get('remark', ''), targets))

    lines = [
        '// 由 scripts/import_routes.py 从 tsm-hub config.json 生成（勿手改）。',
        '// api_key 仅为 env: 引用，明文密钥不落本文件。',
        'export func providers() {',
        '  return {',
    ]
    for pid, p in providers.items():
        lines.append('    %s: { base: %s, key_env: %s, enabled: %s },' % (
            q(pid), q(p['base']), q(p['key_env']), 'true' if p['enabled'] else 'false'))
    lines += ['  };', '}', '', 'export func routes() {', '  return [']
    for model, strategy, remark, targets in routes:
        lines.append('    { model: %s, strategy: %s, remark: %s, targets: [' % (
            q(model), q(strategy), q(remark)))
        for pid, mdl, weight, prio in targets:
            lines.append('      { provider_id: %s, model: %s, weight: %d, priority: %d },' % (
                q(pid), q(mdl), weight, prio))
        lines.append('    ] },')
    lines += ['  ];', '}', '']

    with open(out, 'w') as f:
        f.write('\n'.join(lines))
    print('providers=%d routes=%d targets=%d -> %s' % (
        len(providers), len(routes), sum(len(r[3]) for r in routes), out))


if __name__ == '__main__':
    main()
