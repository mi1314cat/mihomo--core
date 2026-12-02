#!/usr/bin/env python3
"""
validate.py — 严格字段白名单校验

为什么需要它：
    Mihomo 的配置解码器 **静默忽略未知键**。实测写 `totally-bogus-key: zzz`
    后 `mihomo -t` 依然输出 "test is successful"。
    也就是说 `-t` 只能证明"能解析"，不能证明"字段生效"。
    一个拼错的键 = 服务正常启动 + 功能静默失效。

本脚本做三件事：
    1. 拦截 **已删除 / 已废弃** 字段（ERROR，附版本号与替代方案）
    2. 拦截 **拼写错误 / 不存在的键**（WARN，指向最接近的合法键）
    3. 校验结构陷阱（类型错误、必填缺失、users 形态等）

用法:
    python3 validate.py --conf /root/catmi/mihomo/conf [--bin /path/to/mihomo]
退出码: 0 通过 / 1 有 ERROR / 2 用法错误
"""
from __future__ import annotations

import argparse
import glob
import os
import re
import sys

try:
    import yaml
except ImportError:
    print("[ERR] 需要 PyYAML: pip3 install pyyaml", file=sys.stderr)
    sys.exit(2)

# =============================================================
# 已删除 / 已废弃 —— 内核不会报错，只会忽略或打一条 ERROR
# key: (版本, 说明, 替代方案)
# =============================================================
REMOVED = {
    "global-client-fingerprint": ("v1.19.27", "顶层全局指纹已删除", "在每个 proxy 上写 client-fingerprint"),
    "override-tuple": ("-", "sniffer.override-tuple 已删除", "使用 sniff.<协议>.override-destination"),
    "ca": ("v1.19.14", "证书校验用的 ca 已删除", "使用 fingerprint"),
    "ca-str": ("v1.19.14", "证书校验用的 ca-str 已删除", "使用 fingerprint"),
    "script": ("-", "顶层 script 不被支持", "-"),
    "ecn": ("-", "顶层 ecn 不被支持", "experimental.quic-go-disable-ecn"),
    "quic": ("-", "顶层 quic 不被支持", "experimental.quic-go-disable-gso"),
    "geoip": ("-", "顶层 geoip 不被支持", "规则里用 GEOIP, 或 geox-url"),
    "geosite": ("-", "顶层 geosite 不被支持", "规则里用 GEOSITE, 或 geox-url"),
    "sniffing": ("已废弃", "请改用 sniff", "sniff: {HTTP/TLS/QUIC}"),
    "port-whitelist": ("已废弃", "请改用 sniff", "sniff: {HTTP/TLS/QUIC}"),
}

REMOVED_IN_GROUP = {
    "routing-mark": ("v1.19.6→11", "分组上的 routing-mark 已删除", "-"),
    "interface-name": ("v1.19.6→11", "分组上的 interface-name 已删除", "-"),
    "dialer-proxy": ("-", "分组上不允许 dialer-proxy", "-"),
}

REMOVED_GROUP_TYPES = {
    "relay": "relay 分组已于 v1.19.17 移除，请使用 dialer-proxy",
    "ssid": "ssid 分组不受支持",
}

# listener 上用错位置的键（放 proxy 才有效）
LISTENER_FORBIDDEN = {
    "ws-opts": "listener 端请用平铺的 ws-path（proxy 端才用 ws-opts）",
    "smux": "smux 仅支持 proxy 端，listener 端请用 mux-option",
    "packet-encoding": "packet-encoding 仅支持 proxy 端",
    "packet-addr": "仅支持 proxy 端",
    "xudp": "仅支持 proxy 端",
    # ★ xhttp 的两个键分属两侧，写错一侧内核静默忽略：
    #   listener 只有 xhttp-config（listener/inbound/vless.go:17），
    #   xhttp-opts / download-settings 只存在于 proxy（adapter/outbound/vless.go:78-118）。
    "xhttp-opts": "listener 端请用 xhttp-config（xhttp-opts 仅 proxy 端有效）",
    # listener 端结构性没有 h2（listener/inbound/vless.go:12-30 无该字段），
    # 客户端写 network: h2 而服务端什么都不写 = 永远握手失败。
    "h2-opts": "listener 端没有 h2 传输；h2-opts 仅 proxy 端有效（且无服务端可配对）",
    "http-opts": "listener 端请用 ws-path / grpc-service-name / xhttp-config",
}

# =============================================================
# 合法键集合（按内核 v1.19.32 struct tag 整理）
# =============================================================
TOP = {
    "port", "socks-port", "mixed-port", "redir-port", "tproxy-port", "mixed",
    "allow-lan", "bind-address", "lan-allowed-ips", "lan-disallowed-ips",
    "authentication", "skip-auth-prefixes", "mode", "log-level", "ipv6",
    "external-controller", "external-controller-tls", "secret",
    "external-controller-cors", "external-controller-unix", "external-controller-pipe",
    "external-controller-routing-mark", "external-doh-server",
    "external-ui", "external-ui-url", "external-ui-name",
    "unified-delay", "tcp-concurrent", "find-process-mode",
    "keep-alive-interval", "keep-alive-idle", "disable-keep-alive",
    "profile", "geodata-mode", "geo-auto-update", "geo-update-interval",
    "geodata-loader", "geosite-matcher", "geox-url",
    "sniffer", "tun", "dns", "hosts", "rule-providers", "rules", "sub-rules",
    "listeners", "proxies", "proxy-groups", "proxy-providers", "tunnels",
    # 出站: 服务端主动连出去时用的链路。与 proxies (入站节点) 独立。
    # 内核 config/config.go 有这个顶层键 (已用 mihomo -t 实测 v1.19.32 通过)。
    "outbounds",
    "ntp", "iptables", "tls", "experimental", "global-ua", "etag-support",
    # 内核 config/config.go:434-435 确有这两个顶层键, 之前漏了会被误报
    "interface-name", "routing-mark",
    "clash-for-android", "ss-config", "vmess-config", "tuic-server",
    "inbound-tfo", "inbound-mptcp", "sniffer",
}

DNS = {
    "enable", "prefer-h3", "ipv6", "ipv6-timeout", "use-hosts", "use-system-hosts",
    "respect-rules", "nameserver", "fallback", "fallback-filter", "fallback-lazy-query",
    "listen", "listen-routing-mark", "enhanced-mode", "fake-ip-range", "fake-ip-range6",
    "fake-ip-filter", "fake-ip-filter-mode", "fake-ip-ttl", "default-nameserver",
    "cache-algorithm", "cache-max-size", "nameserver-policy", "proxy-server-nameserver",
    "proxy-server-nameserver-policy", "direct-nameserver", "direct-nameserver-follow-policy",
}

SNIFF = {
    "enable", "override-destination", "force-dns-mapping", "parse-pure-ip",
    "force-domain", "skip-src-address", "skip-dst-address", "skip-domain", "sniff",
}
SNIFF_PROTO = {"override-destination", "ports"}

TUN = {
    "enable", "device", "stack", "dns-hijack", "auto-route", "auto-redirect",
    "auto-detect-interface", "mtu", "gso", "gso-max-size", "inet6-address",
    "iproute2-table-index", "iproute2-rule-index", "auto-redirect-input-mark",
    "auto-redirect-output-mark", "auto-redirect-iproute2-fallback-rule-index",
    "loopback-address", "route-address", "route-exclude-address",
    "route-address-set", "route-exclude-address-set",
    "include-interface", "exclude-interface",
    "include-uid", "include-uid-range", "exclude-uid", "exclude-uid-range",
    "exclude-src-port", "exclude-src-port-range", "exclude-dst-port", "exclude-dst-port-range",
    "include-android-user", "include-package", "exclude-package",
    "include-mac-address", "exclude-mac-address",
    "endpoint-independent-nat", "udp-timeout", "icmp-timeout", "disable-icmp-forwarding",
    "congestion-controller", "file-descriptor", "recvmsgx", "sendmsgx",
    "inet4-route-address", "inet6-route-address",
    "inet4-route-exclude-address", "inet6-route-exclude-address",
    "inet4-address",  # 仅 tun listener
}
TUN_STACKS = {"gvisor", "system", "mixed", "mips"}

BASE_LISTENER = {"name", "type", "listen", "port", "rule", "proxy", "routing-mark"}
LISTENER = {
    "vless": BASE_LISTENER | {
        "users", "decryption", "ws-path", "xhttp-config", "grpc-service-name",
        "certificate", "private-key", "client-auth-type", "client-auth-cert",
        "ech-key", "allow-insecure", "shadow-tls", "res-tls", "jls-config",
        "reality-config", "mux-option"},
    "vmess": BASE_LISTENER | {
        "users", "ws-path", "grpc-service-name", "certificate", "private-key",
        "client-auth-type", "client-auth-cert", "ech-key", "shadow-tls", "res-tls",
        "jls-config", "reality-config", "tlsmirror-config", "mekya-config",
        "mkcp-config", "mux-option"},
    "trojan": BASE_LISTENER | {
        "users", "ws-path", "grpc-service-name", "certificate", "private-key",
        "client-auth-type", "client-auth-cert", "ech-key", "allow-insecure",
        "shadow-tls", "res-tls", "jls-config", "reality-config", "mux-option",
        "ss-option"},
    "hysteria2": BASE_LISTENER | {
        "users", "obfs", "obfs-password", "obfs-min-packet-size", "obfs-max-packet-size",
        "certificate", "private-key", "client-auth-type", "client-auth-cert", "ech-key",
        "max-idle-time", "alpn", "up", "down", "ignore-client-bandwidth",
        "masquerade", "cwnd", "bbr-profile", "udp-mtu", "mux-option",
        "initial-stream-receive-window", "max-stream-receive-window",
        "initial-connection-receive-window", "max-connection-receive-window"},
    "tuic": BASE_LISTENER | {
        "token", "users", "certificate", "private-key", "client-auth-type",
        "client-auth-cert", "ech-key", "congestion-controller", "max-idle-time",
        "authentication-timeout", "alpn", "max-udp-relay-packet-size", "cwnd",
        "bbr-profile", "mux-option"},
    "anytls": BASE_LISTENER | {
        "users", "certificate", "private-key", "client-auth-type", "client-auth-cert",
        "ech-key", "shadow-tls", "res-tls", "jls-config", "allow-insecure",
        "padding-scheme"},
    "shadowsocks": BASE_LISTENER | {
        "password", "cipher", "udp", "mux-option", "shadow-tls", "res-tls",
        "jls-config", "kcp-tun", "simple-obfs"},
    "snell": BASE_LISTENER | {
        "psk", "version", "udp", "mode", "obfs-opts", "shadow-tls", "res-tls",
        "jls-config"},
    # mieru listener —— listener/inbound/mieru.go:27-33
    #   transport 是必填 (缺了 mihomo -t 报 "has unset fields: transport")
    #   users 是 map (用户名 -> 密码), 不是 list
    "mieru": BASE_LISTENER | {
        "transport", "users", "traffic-pattern", "user-hint-is-mandatory"},
    # sudoku listener —— listener/inbound/sudoku.go:15-39
    #   注意是 `aead-method` (不是 aead); HTTPMask 有对象与平铺两套兼容写法。
    "sudoku": BASE_LISTENER | {
        "key", "aead-method", "padding-min", "padding-max", "table-type",
        "handshake-timeout", "enable-pure-downlink", "custom-table",
        "custom-tables", "disable-http-mask", "http-mask-mode", "path-root",
        "fallback", "httpmask", "mux-option"},
    "socks": BASE_LISTENER | {"users", "udp", "certificate", "private-key",
                               "client-auth-type", "client-auth-cert", "ech-key",
                               "reality-config"},
    "mixed": BASE_LISTENER | {"users", "udp", "certificate", "private-key",
                              "client-auth-type", "client-auth-cert", "ech-key",
                              "reality-config"},
    "http": BASE_LISTENER | {"users", "certificate", "private-key",
                             "client-auth-type", "client-auth-cert", "ech-key",
                             "reality-config"},
    "tproxy": BASE_LISTENER | {"udp"},
    "redir": BASE_LISTENER,
    # tunnel listener —— 端口转发 (TCP/UDP 转发) 用。
    #
    # ★ 踩过的坑, 别再改回 direct:
    #   直觉上端口转发应该写 `type: direct`, 但内核**没有**这个 listener 类型,
    #   mihomo -t 会直接报 `listener N: unsupport proxy type: direct`。
    #   而且这个报错**不会**在面板上体现为"端口转发坏了", 只表现为
    #   "整批配置校验不过" —— 因为它和节点共用同一个 listeners 数组。
    #
    #   正确写法 (已用 mihomo -t v1.19.32 逐字段实测):
    #       type: tunnel
    #       network: [tcp]        # 必须**列表**, 写成标量报 'network' is not a slice
    #       target: host:port     # 无 ,omitempty => 缺了报 "has unset fields"
    #       override-destination: bool
    "tunnel": BASE_LISTENER | {"network", "target", "override-destination"},
}
LISTENER_TYPES = set(LISTENER) | {"tun", "tunnel"}

# 出站 (outbounds 段) 的字段白名单。
#   common/direct/reject/reject-drop 无额外字段;
#   socks5/http 需要 server+port;
#   其余走 dialer-proxy 的协议与 PROXY 同构 —— 这里不重复列全, 只在
#   check_outbounds 里按类型挑对应的白名单。
OUTBOUND_BASE = {"name", "type", "udp", "interface-name", "routing-mark",
                 "ip-version", "dialer-proxy", "tfo", "mptcp"}
OUTBOUND_UPSTREAM = OUTBOUND_BASE | {"server", "port", "username", "password",
                                     "tls", "skip-cert-verify", "sni",
                                     "client-fingerprint", "fingerprint"}
# 可接受的出站类型 (内核 outbound/ 下实际实现的)
OUTBOUND_TYPES = {"direct", "reject", "reject-drop", "pass", "compatible",
                  "socks5", "http", "ss", "snell", "vmess", "vless", "trojan",
                  "hysteria2", "tuic", "anytls", "shadow-tls", "wireguard"}

BASE_PROXY = {"name", "server", "port", "type", "udp", "tfo", "mptcp",
              "interface-name", "routing-mark", "ip-version", "dialer-proxy", "smux"}
TLS_PROXY = {"tls", "alpn", "skip-cert-verify", "name-cert-verify", "fingerprint",
             "certificate", "private-key", "ech-opts"}
PROXY = {
    "vless": BASE_PROXY | TLS_PROXY | {
        "uuid", "flow", "packet-addr", "xudp", "packet-encoding", "encryption",
        "network", "shadow-tls-opts", "restls-opts", "jls-opts", "reality-opts",
        "http-opts", "h2-opts", "grpc-opts", "ws-opts", "xhttp-opts",
        "servername", "client-fingerprint"},
    "vmess": BASE_PROXY | TLS_PROXY | {
        "uuid", "alterId", "cipher", "network", "shadow-tls-opts", "restls-opts",
        "jls-opts", "reality-opts", "tlsmirror-opts", "mekya-opts", "mkcp-opts",
        "http-opts", "h2-opts", "grpc-opts", "ws-opts", "packet-addr", "xudp",
        "packet-encoding", "global-padding", "authenticated-length",
        "servername", "client-fingerprint"},
    "trojan": BASE_PROXY | TLS_PROXY | {
        "password", "sni", "network", "shadow-tls-opts", "restls-opts", "jls-opts",
        "reality-opts", "grpc-opts", "ws-opts", "ss-opts", "client-fingerprint"},
    "ss": BASE_PROXY | {"password", "cipher", "plugin", "plugin-opts",
                        "udp-over-tcp", "udp-over-tcp-version", "client-fingerprint"},
    "hysteria2": BASE_PROXY | TLS_PROXY | {
        "ports", "hop-interval", "up", "down", "password", "obfs", "obfs-password",
        "obfs-min-packet-size", "obfs-max-packet-size", "sni", "cwnd", "bbr-profile",
        "udp-mtu", "handshake-timeout", "realm-opts", "initial-stream-receive-window",
        "max-stream-receive-window", "initial-connection-receive-window",
        "max-connection-receive-window", "client-fingerprint"},
    "tuic": BASE_PROXY | {
        "token", "uuid", "password", "ip", "heartbeat-interval", "alpn", "reduce-rtt",
        "request-timeout", "udp-relay-mode", "congestion-controller", "disable-sni",
        "max-udp-relay-packet-size", "fast-open", "max-open-streams", "cwnd",
        "bbr-profile", "skip-cert-verify", "name-cert-verify", "fingerprint",
        "certificate", "private-key", "recv-window-conn", "recv-window",
        "disable-mtu-discovery", "max-datagram-frame-size", "sni", "ech-opts",
        "udp-over-stream", "udp-over-stream-version", "client-fingerprint"},
    "anytls": BASE_PROXY | TLS_PROXY | {
        "password", "sni", "shadow-tls-opts", "restls-opts", "jls-opts",
        "client-metadata", "idle-session-check-interval", "idle-session-timeout",
        "min-idle-session", "disable-reuse", "client-fingerprint"},
    "snell": BASE_PROXY | {
        "psk", "version", "udp", "reuse", "mode", "obfs-opts",
        "client-fingerprint"},
    "socks5": BASE_PROXY | TLS_PROXY | {"username", "password"},
    "http": BASE_PROXY | TLS_PROXY | {"username", "password", "sni", "headers"},
    "wireguard": BASE_PROXY,
    "ssh": BASE_PROXY,
    # mieru proxy —— adapter/outbound/mieru.go:35-47
    #   ★ 客户端字段是 username/password/port-range，**没有** users；
    #     原表把 listener 的 users 误挂到 proxy 上，会把真字段当未知键剔掉。
    "mieru": BASE_PROXY | {
        "port-range", "transport", "username", "password", "multiplexing",
        "handshake-mode", "traffic-pattern"},
    # sudoku proxy —— adapter/outbound/sudoku.go:38-57
    "sudoku": BASE_PROXY | {
        "key", "aead-method", "padding-min", "padding-max", "table-type",
        "enable-pure-downlink", "http-mask", "http-mask-mode", "http-mask-tls",
        "http-mask-host", "path-root", "multiplex", "http-mask-multiplex",
        "httpmask", "custom-table", "custom-tables"},
    "direct": BASE_PROXY, "reject": BASE_PROXY, "pass": BASE_PROXY,
    "dns": BASE_PROXY, "compatible": BASE_PROXY,
}
# 补充协议 —— 字段名逐个对照 adapter/outbound/<proto>.go
PROXY["openvpn"] = {
    "server", "port", "proto", "dev", "cipher", "data-ciphers",
    "data-ciphers-fallback", "auth", "comp-lzo", "ca", "cert", "key",
    "tls-auth", "key-direction", "tls-crypt", "tls-crypt-v2", "username",
    "password", "peer-info", "ping", "ping-restart", "tran-window",
    "handshake-timeout", "mtu", "udp", "ip-stack", "remote-dns-resolve", "dns",
}
PROXY["tailscale"] = {
    "hostname", "auth-key", "control-url", "state-dir", "ephemeral", "udp",
    "accept-routes", "exit-node", "exit-node-allow-lan-access",
}
PROXY["hysteria"] = {
    "port", "ports", "protocol", "obfs-protocol", "up", "up-speed", "down",
    "down-speed", "auth", "auth-str", "obfs", "sni", "ech-opts",
    "skip-cert-verify", "name-cert-verify", "fingerprint", "certificate",
    "private-key", "alpn", "recv-window-conn", "recv-window",
    "disable-mtu-discovery", "fast-open", "hop-interval",
} | TLS_PROXY | BASE_PROXY

# 死字段: 内核保留了 yaml tag, 但代码里从不读取 —— 写了不报错也不生效。
# vless.ws-headers 就是典型 (真正生效的是 ws-opts.headers)。
DEAD_FIELDS = {
    ("vless", "ws-headers"),
    ("vmess", "ws-headers"),
}

PROXY_TYPES = set(PROXY)

# -------------------------------------------------------------
# Snell / Mieru / Sudoku 枚举 (逐项对照 v1.19.32 源码)
# -------------------------------------------------------------
SNELL_VERSIONS = {1, 2, 3, 4, 5, 6}
MIERU_TRANSPORTS = {"TCP", "UDP"}
MIERU_MULTIPLEXING = {"MULTIPLEXING_OFF", "MULTIPLEXING_LOW",
                      "MULTIPLEXING_MIDDLE", "MULTIPLEXING_HIGH",
                      "MULTIPLEXING_DEFAULT"}
MIERU_HANDSHAKE = {"HANDSHAKE_STANDARD", "HANDSHAKE_NO_WAIT"}
SNELL_V6_MODES = {"", "default", "unshaped", "unsafe-raw"}
SUDOKU_AEAD = {"chacha20-poly1305", "aes-128-gcm", "none"}
SUDOKU_TABLE_TYPES = {"prefer_ascii", "prefer_entropy", "ascii", "entropy",
                      "up_ascii_down_entropy", "up_entropy_down_ascii"}
SUDOKU_HTTP_MASK_MODES = {"", "legacy", "stream", "poll", "auto", "ws"}
SUDOKU_MUX_MODES = {"", "off", "auto", "on"}
SUDOKU_HTTPMASK_LISTENER = {"disable", "mode", "path-root"}
SUDOKU_HTTPMASK_PROXY = {"disable", "mode", "tls", "host", "path-root", "multiplex"}

TRANSPORT_OPTS = {
    "ws-opts": {"path", "headers", "max-early-data", "early-data-header-name",
                "v2ray-http-upgrade", "v2ray-http-upgrade-fast-open"},
    "grpc-opts": {"grpc-service-name", "grpc-user-agent", "ping-interval",
                  "max-connections", "min-streams", "max-streams"},
    "http-opts": {"method", "path", "headers"},
    "h2-opts": {"host", "path"},
    "reality-opts": {"public-key", "short-id", "support-x25519mlkem768"},
    # proxy 侧 xhttp-opts —— 键名逐个对照 adapter/outbound/vless.go:XHTTPOptions。
    # 只列 8 个键会把合法的 xhttp 配置判成未知字段, 校验一旦覆盖客户端就会满屏误报。
    "xhttp-opts": {
        "path", "host", "mode", "headers", "no-grpc-header",
        "uplink-http-method",
        "x-padding-bytes", "x-padding-obfs-mode", "x-padding-key",
        "x-padding-header", "x-padding-placement", "x-padding-method",
        "session-placement", "session-key", "session-table", "session-length",
        "seq-placement", "seq-key",
        "uplink-data-placement", "uplink-data-key", "uplink-chunk-size",
        "sc-max-each-post-bytes", "sc-min-posts-interval-ms",
        "reuse-settings", "download-settings",
    },
    # listener 侧 xhttp-config —— 逐键对照 listener/inbound/vless.go:XHTTPConfig
    # (21 个 tag)。**绝不能**从上面的 xhttp-opts 继承：那会放行
    # download-settings / reuse-settings / headers / no-grpc-header /
    # session-table / session-length / sc-min-posts-interval-ms 这些
    # 只有 proxy 才有的键，而它们在 listener 上会被内核静默忽略 ——
    # 这正是"严格校验通过、节点却连不上"那一类事故的入口。
    "xhttp-config": {
        "path", "host", "mode",
        "x-padding-bytes", "x-padding-obfs-mode", "x-padding-key",
        "x-padding-header", "x-padding-placement", "x-padding-method",
        "uplink-http-method",
        "session-placement", "session-key", "seq-placement", "seq-key",
        "uplink-data-placement", "uplink-data-key", "uplink-chunk-size",
        "no-sse-header", "sc-stream-up-server-secs", "sc-max-buffered-posts",
        "sc-max-each-post-bytes",
    },
}
# XHTTP 嵌套子结构 (adapter/outbound/vless.go:XHTTPReuseSettings)
XHTTP_REUSE_OPTS = {"max-concurrency", "max-connections", "c-max-reuse-times",
                    "h-max-request-times", "h-max-reusable-secs", "h-keep-alive-period"}

# 只存在于 proxy 侧的 xhttp 键。写在 listener 的 xhttp-config 上是 ERROR
# （内核不报错、只丢弃 => 生成器会以为功能已开）。
XHTTP_CONFIG_OUTBOUND_ONLY = {
    "download-settings": "download-settings 只有 proxy 端实现（upload/download 分离必须由客户端指到另一个入口）；listener 上写它会被静默丢弃",
    "reuse-settings": "reuse-settings（XMUX）只有 proxy 端实现",
    "headers": "headers 只有 proxy 端 xhttp-opts 有（listener 用 host）",
    "no-grpc-header": "no-grpc-header 只有 proxy 端有",
    "session-table": "session-table 只有 proxy 端有",
    "session-length": "session-length 只有 proxy 端有",
    "sc-min-posts-interval-ms": "sc-min-posts-interval-ms 只有 proxy 端有（listener 侧叫 sc-stream-up-server-secs）",
}

# adapter/outbound/vless.go:XHTTPDownloadSettings —— 一份 proxy 定义 + xhttp 的
# path/host/headers/reuse-settings。**没有 mode / security / network**：
# 明文是 tls: false，安全层 realities/stls 用各自的 *-opts 子块表达。
XHTTP_DOWNLOAD_SETTINGS_KEYS = {
    # xhttp part
    "path", "host", "headers", "reuse-settings",
    # proxy part
    "server", "port", "tls", "alpn", "ech-opts", "shadow-tls-opts",
    "restls-opts", "jls-opts", "reality-opts", "skip-cert-verify",
    "name-cert-verify", "fingerprint", "certificate", "private-key",
    "servername", "client-fingerprint",
}

# -------------------------------------------------------------
# listener 嵌套块（mkcp-config / mekya-config / mux-option /
# reality-config / shadow-tls）—— 都是 listener/inbound/*.go 的 inbound tag。
# 以前这几块**完全没有校验**：mekya-config.up/down、mkcp-config.read-buffer-size
# 这种不存在的键一路"严格校验通过"。
# -------------------------------------------------------------
MKCP_CONFIG_KEYS = {"enable", "mtu", "tti", "uplink-capacity", "downlink-capacity",
                    "congestion", "write-buffer", "read-buffer", "seed", "header"}
MKCP_OPTS_KEYS = MKCP_CONFIG_KEYS - {"enable"}          # adapter/outbound/vmess.go:91-101
MEKYA_CONFIG_KEYS = {"enable", "url", "h2-pool-size", "max-write-delay",
                     "max-request-size", "polling-interval-initial",
                     "max-write-size", "max-write-duration-ms",
                     "max-simultaneous-write-connection", "packet-writing-buffer",
                     "kcp"}
MEKYA_OPTS_KEYS = MEKYA_CONFIG_KEYS - {"enable"}        # adapter/outbound/vmess.go:117-128
MUX_OPTION_KEYS = {"padding", "brutal"}
BRUTAL_KEYS = {"enabled", "up", "down"}
REALITY_CONFIG_KEYS = {"dest", "private-key", "short-id", "server-names",
                       "max-time-difference", "proxy",
                       "limit-fallback-upload", "limit-fallback-download"}
REALITY_LIMIT_FALLBACK_KEYS = {"after-bytes", "bytes-per-sec", "burst-bytes-per-sec"}
SHADOW_TLS_KEYS = {"enable", "version", "password", "users", "handshake",
                   "handshake-for-server-name", "strict-mode", "wildcard-sni"}
SHADOW_TLS_USER_KEYS = {"name", "password"}
SHADOW_TLS_HANDSHAKE_KEYS = {"dest", "proxy"}

GROUP_TYPES = {"select", "url-test", "fallback", "load-balance"}
GROUP = {
    "name", "type", "proxies", "use", "url", "interval", "timeout",
    "max-failed-times", "empty-fallback", "lazy", "disable-udp", "filter",
    "exclude-filter", "exclude-type", "expected-status", "include-all",
    "include-all-proxies", "include-all-providers", "hidden", "icon",
    "default-selected", "tolerance", "strategy", "hash-key",
}

PROVIDER = {
    "type", "path", "url", "proxy", "interval", "filter", "exclude-filter",
    "exclude-type", "dialer-proxy", "size-limit", "header", "age-secret-key",
    "payload", "health-check",
}
HEALTH_CHECK = {"enable", "url", "interval", "timeout", "lazy", "expected-status"}

RULE_PROVIDER = {
    "type", "behavior", "format", "path", "url", "proxy", "interval",
    "size-limit", "header", "payload", "path-in-bundle",
}
# rule-provider 的 type (vehicle) 只有这三种。**写别的内核不认**, 而且报的错
# 是 "unsupported vehicle type: xxx" —— 与本文件无关的错误名, 很难联想到
# 是 rule-providers 段的问题。
# 已用 mihomo -t v1.19.32 逐个实测:
#   inline —— payload 直接写在配置里 (面板生成的规则集用这个, 不依赖外部文件)
#   file   —— 本地文件
#   http   —— 远程规则集
# ⚠ 注意 **不是 "payload"**。凭直觉写 type: payload 会整批配置校验失败。
RULE_PROVIDER_TYPES = {"inline", "file", "http"}


def _norm_key(k: str) -> str:
    return k.lower().replace("_", "-")


def _closest(key: str, pool) -> str | None:
    import difflib
    c = difflib.get_close_matches(key.lower(), sorted(pool), n=1, cutoff=0.7)
    return c[0] if c else None


class Report:
    def __init__(self):
        self.errors: list[str] = []
        self.warns: list[str] = []

    def err(self, where, msg):
        self.errors.append(f"{where}: {msg}")

    def warn(self, where, msg):
        self.warns.append(f"{where}: {msg}")


# `ca` 在 TLS 型代理上确实已删, 但 openvpn 的 ca 是真实在用的 CA 路径,
# 不能按同一张废弃表一刀切, 否则合法配置被误杀。
REMOVED_EXEMPT = {("openvpn", "ca")}


# allowed 集合的归一化缓存。
# 键用 id(allowed) 而不是集合本身 —— PROXY/TRANSPORT_OPTS 这些表是**模块级
# 常量**, id 稳定; 而 check_keys 也允许传临时集合, 那种情况下算完就用完,
# 不会无限增长 (每个临时集合最多留一条, 随临时对象一起失去引用)。
_ALLOWED_NORM: dict = {}


def check_keys(d, allowed, where, r: Report, ctx="", owner="", unknown_is_error=False):
    if not isinstance(d, dict):
        return
    _key = id(allowed)
    if _key not in _ALLOWED_NORM:
        _ALLOWED_NORM[_key] = frozenset(_norm_key(x) for x in allowed)
    for k, v in d.items():
        nk = _norm_key(k)
        if nk in REMOVED and (owner, nk) not in REMOVED_EXEMPT:
            ver, note, alt = REMOVED[nk]
            r.err(where, f"字段 `{k}` 已废弃/删除 ({ver}) — {note}"
                         + (f"；请改用 `{alt}`" if alt and alt != "-" else ""))
            continue
        if nk in REMOVED_IN_GROUP and ctx == "group":
            ver, note, alt = REMOVED_IN_GROUP[nk]
            r.err(where, f"分组上的 `{k}` 不可用 ({ver}) — {note}")
            continue
        # ★ allowed 必须先归一化再比。
        #   下面 nk 是 _norm_key(k) 的结果 (全小写), 而 allowed 是原文集合,
        #   里面混着 `alterId` 这种驼峰键 —— `nk in allowed` 于是恒为 False,
        #   每一个 vmess 节点都会被误报「未知键 alterId」, 而它给出的建议
        #   还是「是否想写 alterId?」(建议与原键相同, 等于没有建议)。
        #   这类误报比不报更糟: 用户会以为自己的配置真的有问题。
        if nk in _ALLOWED_NORM.get(id(allowed), frozenset()) or nk in allowed:
            continue
        near = _closest(k, allowed)
        msg = (f"未知键 `{k}`（内核会静默忽略）"
               + (f"；是否想写 `{near}`？" if near else ""))
        # 嵌套块 (xhttp-config / mkcp-config / mekya-config / mux-option /
        # reality-config / shadow-tls) 里写错键 = 该功能静默失效, 与顶层
        # "多带一个无害键" 不是一个量级 —— 那里必须报 ERROR 才算拦住。
        if unknown_is_error:
            r.err(where, msg + " 该块是功能开关, 键名错误等于功能不存在")
        else:
            r.warn(where, msg)


def strip_unknown(proxy: dict) -> tuple:
    """按节点类型剔掉内核不认的字段, 返回 (清理后的 dict, 被剔掉的字段名)。

    为什么必须做: mihomo 核心遇到不认识的键**不报错, 只是静默忽略**。
    于是从别的内核导出的订阅、或自己手写的节点里混进的字段 (最常见的是
    username —— 它只对 socks5/http/openvpn 合法, 却在几乎所有分享链接里
    都带着) 会一路带进最终配置。表现为"字段看着挺对, 就是不生效",
    而没有任何一条错误指向真正的原因。

    不做剔除 vs 剔除, 唯一差别是**没人知道** vs **配置干净**;
    但后者能让人一眼看出这份配置是自己写的, 而不是从别处搬来的。
    """
    if not isinstance(proxy, dict):
        return proxy, []
    t = str(proxy.get("type") or "").lower() or None
    allowed = PROXY.get(t) if t else None
    if allowed is None:
        return dict(proxy), []      # 类型都不认识, 交给上游的类型过滤去处理
    # name/server/port 是所有节点都要的; 具体字段再按类型并上
    keep = BASE_PROXY | allowed
    dropped = [k for k in proxy if k not in keep]
    if not dropped:
        return dict(proxy), []
    return {k: v for k, v in proxy.items() if k not in set(dropped)}, dropped


def check_outbounds(cfg, r: Report):
    """校验 outbounds 段 (服务端出站管理用)。"""
    seen = set()
    for i, o in enumerate(cfg.get("outbounds") or []):
        if not isinstance(o, dict):
            continue
        w = f"outbounds[{i}]({o.get('name','?')})"
        t = o.get("type")
        if t not in OUTBOUND_TYPES:
            r.err(w, f"不支持的 outbound 类型 `{t}`；"
                     f"可用: {', '.join(sorted(OUTBOUND_TYPES))}")
            continue
        # 需要上游地址的类型
        if t in ("socks5", "http"):
            check_keys(o, OUTBOUND_UPSTREAM, w, r, owner=t)
            if "server" not in o:
                r.err(w, f"{t} 出站缺少 server")
            if "port" not in o:
                r.err(w, f"{t} 出站缺少 port")
        elif t in PROXY_TYPES:
            # 与入站 proxy 同构的协议, 复用 PROXY 白名单
            check_keys(o, PROXY[t] | OUTBOUND_BASE, w, r, owner=t)
        else:
            check_keys(o, OUTBOUND_BASE, w, r, owner=t)
        n = o.get("name")
        if n:
            if n in seen:
                r.err(w, f"出站名称 `{n}` 重复 —— rules 里按名字引用, 重名无法区分")
            seen.add(n)


def _check_snell_common(d: dict, w: str, r: Report, listener: bool) -> None:
    """Snell 字段检查 —— listener/inbound/snell.go 与 adapter/outbound/snell.go。"""
    if not str(d.get("psk") or "").strip():
        r.err(w, "snell 缺少 psk（内核启动会硬失败）")
    v = 0
    ver = d.get("version")
    if ver is not None:
        try:
            v = int(ver)
        except (TypeError, ValueError):
            r.err(w, f"snell.version=`{ver}` 不是整数")
            v = 0
        if v and v not in SNELL_VERSIONS:
            r.err(w, f"snell.version={v} 无效；可用 1-6（推荐 4；v6 需内核 >= v1.19.34）")
        if d.get("udp") and v and v < 3:
            r.warn(w, f"snell v{v} 不支持 UDP —— udp: true 会被忽略，建议 v3/v4/v5/v6")
        if v == 6:
            psk = str(d.get("psk") or "").encode()
            if not 12 <= len(psk) <= 255:
                r.err(w, f"snell v6 的 psk 长度必须 12-255 字节（当前 {len(psk)}）")
    mode = str(d.get("mode") or "").strip()
    if mode and v != 6:
        r.err(w, f"snell.mode 仅 v6 支持（当前 version={v or '未写'}）")
    if v == 6:
        if mode not in SNELL_V6_MODES:
            r.err(w, f"snell v6 mode=`{mode}` 无效；可用 default / unshaped / unsafe-raw")
        if mode == "unsafe-raw":
            r.warn(w, "snell v6 unsafe-raw 去掉了加密，仅用于调试，不要用于真实出网")
    obfs = d.get("obfs-opts")
    if obfs is not None:
        if not isinstance(obfs, dict):
            r.err(w, "snell.obfs-opts 必须是 map（{{mode, host}}）")
        else:
            mode = str(obfs.get("mode") or "").strip().lower()
            allowed_modes = ("", "http", "tls")
            if not listener:
                # proxy 侧还支持这三种封装 (listener 不支持) —— 不拦导入。
                allowed_modes += ("shadow-tls", "restls", "jls")
            if mode not in allowed_modes:
                r.err(w, f"snell obfs mode=`{mode}` 无效；可用 http / tls / 不写"
                         + ("" if listener else " / shadow-tls / restls / jls"))
            if mode and not str(obfs.get("host") or "").strip():
                r.warn(w, "snell obfs 开了但 host 为空 —— 客户端 Host 对不上会连不上")
            if v == 6 and mode in ("http", "tls"):
                r.err(w, "snell v6 不支持 http/tls obfs（v6 用 PSK 派生整形替代）")
    if listener and "reuse" in d:
        r.warn(w, "reuse 只在 snell 客户端 (proxy) 生效，listener 上写了也不会读")


def _check_mieru_common(d: dict, w: str, r: Report, listener: bool) -> None:
    """Mieru 字段检查 —— listener/inbound/mieru.go 与 adapter/outbound/mieru.go。"""
    tr = str(d.get("transport") or "")
    if tr not in MIERU_TRANSPORTS:
        r.err(w, f"mieru.transport=`{tr}` 无效；必须是 TCP 或 UDP（listener 缺了会硬失败）")
    if listener:
        us = d.get("users")
        if not isinstance(us, dict) or not us:
            r.err(w, "mieru listener 的 users 必须是非空 map（用户名: 密码）")
        else:
            for k, v in us.items():
                if not str(k).strip() or not isinstance(v, str) or not v:
                    r.err(w, f"mieru.users[{k!r}] 必须是非空字符串密码")
    else:
        if not str(d.get("username") or "").strip():
            r.err(w, "mieru 客户端缺少 username")
        if not str(d.get("password") or "").strip():
            r.err(w, "mieru 客户端缺少 password")
        has_port = d.get("port") not in (None, "")
        has_range = str(d.get("port-range") or "").strip() != ""
        if has_port and has_range:
            r.err(w, "mieru 的 port 与 port-range 不能同时写（内核会拒绝）")
        if not has_port and not has_range:
            r.err(w, "mieru 客户端需要 port 或 port-range")
        if has_range and not re.fullmatch(r"\d{1,5}-\d{1,5}", str(d["port-range"]).strip()):
            r.err(w, f"mieru.port-range=`{d['port-range']}` 格式无效（如 20000-20010）")
        mp = d.get("multiplexing")
        if mp and str(mp) not in MIERU_MULTIPLEXING:
            r.err(w, f"mieru.multiplexing=`{mp}` 无效；可用 "
                     f"{', '.join(sorted(MIERU_MULTIPLEXING))}")
        hs = d.get("handshake-mode")
        if hs and str(hs) not in MIERU_HANDSHAKE:
            r.err(w, f"mieru.handshake-mode=`{hs}` 无效；可用 "
                     f"{', '.join(sorted(MIERU_HANDSHAKE))}")
        tp = d.get("traffic-pattern")
        if tp:
            import base64
            try:
                base64.b64decode(str(tp), validate=True)
            except Exception:                                # noqa: BLE001
                r.warn(w, "mieru.traffic-pattern 不是合法 base64 —— 内核解析失败会让"
                          "整份 provider 归零，建议留空或粘贴 mieru 导出的原始值")


def _sudoku_custom_table_ok(s: str) -> bool:
    s = str(s or "").strip().lower()
    return (len(s) == 8 and s.count("x") == 2 and s.count("p") == 2
            and s.count("v") == 4 and set(s) <= {"x", "p", "v"})


def _check_sudoku_common(d: dict, w: str, r: Report, listener: bool) -> None:
    """Sudoku 字段检查 —— listener/inbound/sudoku.go 与 adapter/outbound/sudoku.go。"""
    if not str(d.get("key") or "").strip():
        r.err(w, "sudoku 缺少 key（内核启动会硬失败）")
    aead = d.get("aead-method")
    if aead is not None and str(aead) not in SUDOKU_AEAD:
        r.err(w, f"sudoku.aead-method=`{aead}` 无效；可用 "
                 f"{', '.join(sorted(SUDOKU_AEAD))}（注意不是 aead）")
    def _pad_int(v):
        if isinstance(v, bool):
            return None
        if isinstance(v, int):
            return v
        if isinstance(v, str) and v.strip().isdigit():
            return int(v.strip())          # 内核弱类型接受 "10"
        return None
    pmin, pmax = _pad_int(d.get("padding-min")), _pad_int(d.get("padding-max"))
    for nm, raw, pv in (("padding-min", d.get("padding-min"), pmin),
                        ("padding-max", d.get("padding-max"), pmax)):
        if raw is None:
            continue
        if pv is None or not 0 <= pv <= 100:
            r.err(w, f"sudoku.{nm}={raw!r} 必须是 0-100 的整数")
    if pmin is not None and pmax is not None and pmax < pmin:
        r.err(w, f"sudoku padding-max({pmax}) 必须 >= padding-min({pmin})")
    for nm in ("enable-pure-downlink",):
        v = d.get(nm)
        if v is not None and not isinstance(v, bool):
            r.err(w, f"sudoku.{nm}={v!r} 必须是布尔值 true/false（内核会硬失败）")
    for nm in ("http-mask", "http-mask-tls"):
        v = d.get(nm)
        if v is not None and not isinstance(v, bool):
            r.err(w, f"sudoku.{nm}={v!r} 必须是布尔值 true/false")
    tt = d.get("table-type")
    if tt is not None and str(tt) not in SUDOKU_TABLE_TYPES:
        r.err(w, f"sudoku.table-type=`{tt}` 无效；可用 "
                 f"{', '.join(sorted(SUDOKU_TABLE_TYPES))}")
    ct = d.get("custom-table")
    if ct is not None and not _sudoku_custom_table_ok(ct):
        r.err(w, f"sudoku.custom-table=`{ct}` 必须是 2 个 x、2 个 p、4 个 v 的 8 字符串")
    cts = d.get("custom-tables")
    if cts is not None:
        if not isinstance(cts, list) or not cts:
            r.err(w, "sudoku.custom-tables 必须是非空列表")
        else:
            for one in cts:
                if not _sudoku_custom_table_ok(one):
                    r.err(w, f"sudoku.custom-tables 里的 `{one}` 格式无效")
    hm = d.get("httpmask")
    if hm is not None:
        if not isinstance(hm, dict):
            r.err(w, "sudoku.httpmask 必须是 map")
        else:
            allowed = SUDOKU_HTTPMASK_LISTENER if listener else SUDOKU_HTTPMASK_PROXY
            check_keys(hm, allowed, f"{w}.httpmask", r)
            mode = str(hm.get("mode") or "")
            if mode not in SUDOKU_HTTP_MASK_MODES:
                r.err(w, f"sudoku.httpmask.mode=`{mode}` 无效；可用 "
                         f"legacy/stream/poll/auto/ws")
            pr = str(hm.get("path-root") or "").strip()
            if pr and ("/" in pr.strip("/") or not re.fullmatch(r"[A-Za-z0-9_-]+", pr.strip("/"))):
                r.err(w, "sudoku path-root 只能是单段字母/数字/_/-")
    mode = d.get("http-mask-mode")
    if mode is not None and str(mode) not in SUDOKU_HTTP_MASK_MODES:
        r.err(w, f"sudoku.http-mask-mode=`{mode}` 无效；可用 legacy/stream/poll/auto/ws")
    mux = d.get("multiplex")
    if mux is not None and str(mux) not in SUDOKU_MUX_MODES:
        r.err(w, f"sudoku.multiplex=`{mux}` 无效；可用 off/auto/on")
    if listener:
        port = d.get("port")
        if isinstance(port, str) and "-" in port:
            r.err(w, "sudoku listener 只支持单端口（文档明确 single port）")


def check_listeners(cfg, r: Report):
    for i, it in enumerate(cfg.get("listeners") or []):
        if not isinstance(it, dict):
            continue
        w = f"listeners[{i}]({it.get('name','?')})"
        t = it.get("type")
        if t not in LISTENER_TYPES:
            r.err(w, f"不支持的 listener 类型 `{t}`；"
                     f"可用: {', '.join(sorted(LISTENER_TYPES))}")
            continue
        check_keys(it, LISTENER.get(t, BASE_LISTENER), w, r)
        for bad, hint in LISTENER_FORBIDDEN.items():
            if _norm_key(bad) in {_norm_key(x) for x in it}:
                r.err(w, f"`{bad}` 在 listener 上无效 — {hint}")
        if t == "tun":
            st = it.get("stack")
            if st and st.lower() not in TUN_STACKS:
                r.err(w, f"tun.stack=`{st}` 无效；可用: {', '.join(sorted(TUN_STACKS))}"
                         f"（注意 lwip 已更名为 mips）")
        if t in ("hysteria2", "tuic"):
            if not it.get("certificate") or not it.get("private-key"):
                r.err(w, f"{t} listener 缺少 certificate/private-key（内核会硬失败）")
            us = it.get("users")
            if us is not None and not isinstance(us, dict):
                r.err(w, f"{t} 的 users 必须是 map（名称: 密码），写成 list 会硬报错")
        if t in ("vless", "vmess", "trojan"):
            us = it.get("users")
            if us is not None and not isinstance(us, list):
                r.err(w, f"{t} 的 users 必须是 list（{{username: ...}}），"
                         f"写成 map 会硬报错")
        if t == "snell":
            _check_snell_common(it, w, r, listener=True)
        elif t == "mieru":
            _check_mieru_common(it, w, r, listener=True)
        elif t == "sudoku":
            _check_sudoku_common(it, w, r, listener=True)
        for opt in ("ws-opts", "grpc-opts", "http-opts", "h2-opts",
                    "reality-opts", "xhttp-opts"):
            if isinstance(it.get(opt), dict):
                check_keys(it[opt], TRANSPORT_OPTS.get(opt, set()),
                           f"{w}.{opt}", r)
        _check_listener_nested(it, w, r)


def _check_listener_nested(it: dict, w: str, r: Report) -> None:
    """listener 侧嵌套块的键名校验。

    这几块以前**完全没有校验**（TRANSPORT_OPTS 只覆盖 ws/grpc/http/h2/
    reality/xhttp 的顶层键），于是 `mkcp-config.read-buffer-size`、
    `mekya-config.up/down` 这些内核里根本不存在的键一路"严格校验通过"。
    这些块是功能开关本身，键写错 = 功能静默不存在，所以未知键报 ERROR。
    """
    # xhttp-config —— 逐键对照 listener/inbound/vless.go:XHTTPConfig
    xc = it.get("xhttp-config")
    if isinstance(xc, dict):
        ww = f"{w}.xhttp-config"
        check_keys(xc, TRANSPORT_OPTS["xhttp-config"], ww, r, unknown_is_error=True)
        for k, hint in XHTTP_CONFIG_OUTBOUND_ONLY.items():
            if _norm_key(k) in {_norm_key(x) for x in xc}:
                r.err(ww, f"`{k}` 是 proxy 端字段 — {hint}")

    # mkcp-config —— listener/inbound/mkcp.go:5-16
    mk = it.get("mkcp-config")
    if isinstance(mk, dict):
        ww = f"{w}.mkcp-config"
        check_keys(mk, MKCP_CONFIG_KEYS, ww, r, unknown_is_error=True)
        if not mk.get("enable"):
            r.warn(ww, "缺 `enable: true`：内核不会启用 mKCP，listener 会退化成"
                       "普通 TCP（listener/sing_vmess/server.go:247-263）")

    # mekya-config —— listener/inbound/mekya.go:5-17（kcp 是嵌套 MKCP 块）
    my = it.get("mekya-config")
    if isinstance(my, dict):
        ww = f"{w}.mekya-config"
        check_keys(my, MEKYA_CONFIG_KEYS, ww, r, unknown_is_error=True)
        if not my.get("enable"):
            r.warn(ww, "缺 `enable: true`：内核不会启用 Mekya，listener 会退化成"
                       "普通 TCP（listener/sing_vmess/server.go:277-282）")
        if isinstance(my.get("kcp"), dict):
            check_keys(my["kcp"], MKCP_CONFIG_KEYS, f"{ww}.kcp", r,
                       unknown_is_error=True)

    # mux-option —— listener/inbound/mux.go:5-14 -> listener/sing/sing.go:84-90
    mo = it.get("mux-option")
    if isinstance(mo, dict):
        ww = f"{w}.mux-option"
        check_keys(mo, MUX_OPTION_KEYS, ww, r, unknown_is_error=True)
        if isinstance(mo.get("brutal"), dict):
            check_keys(mo["brutal"], BRUTAL_KEYS, f"{ww}.brutal", r,
                       unknown_is_error=True)

    # reality-config —— listener/inbound/reality.go:5-15
    rc = it.get("reality-config")
    if isinstance(rc, dict):
        ww = f"{w}.reality-config"
        check_keys(rc, REALITY_CONFIG_KEYS, ww, r, unknown_is_error=True)
        # dest/private-key/short-id/server-names 的 tag **没有 omitempty**
        # => 缺一个内核就硬报 "'reality-config' has unset fields"。
        for req in ("dest", "private-key", "short-id", "server-names"):
            if req not in rc:
                r.err(ww, f"缺少必填键 `{req}`（内核硬失败：has unset fields）")
        for lf in ("limit-fallback-upload", "limit-fallback-download"):
            if isinstance(rc.get(lf), dict):
                check_keys(rc[lf], REALITY_LIMIT_FALLBACK_KEYS, f"{ww}.{lf}", r,
                           unknown_is_error=True)

    # shadow-tls —— listener/inbound/shadowtls.go:7-17
    st = it.get("shadow-tls")
    if isinstance(st, dict):
        ww = f"{w}.shadow-tls"
        check_keys(st, SHADOW_TLS_KEYS, ww, r, unknown_is_error=True)
        if isinstance(st.get("handshake"), dict):
            check_keys(st["handshake"], SHADOW_TLS_HANDSHAKE_KEYS,
                       f"{ww}.handshake", r, unknown_is_error=True)
        hfsn = st.get("handshake-for-server-name")
        if isinstance(hfsn, dict):
            for sni, hv in hfsn.items():
                if isinstance(hv, dict):
                    check_keys(hv, SHADOW_TLS_HANDSHAKE_KEYS,
                               f"{ww}.handshake-for-server-name.{sni}", r,
                               unknown_is_error=True)
        if isinstance(st.get("users"), list):
            for j, u in enumerate(st["users"]):
                if isinstance(u, dict):
                    check_keys(u, SHADOW_TLS_USER_KEYS,
                               f"{ww}.users[{j}]", r, unknown_is_error=True)


def _check_xhttp_nested(d: dict, w: str, r: Report) -> None:
    """xhttp-opts 里的嵌套子结构。download-settings 是一整份 proxy 定义,
    字段集与 xhttp-opts 完全不同, 不能按同一份白名单套。"""
    if isinstance(d.get("reuse-settings"), dict):
        check_keys(d["reuse-settings"], XHTTP_REUSE_OPTS, f"{w}.reuse-settings", r)
    if isinstance(d.get("download-settings"), dict):
        ds = d["download-settings"]
        # 逐键对照 adapter/outbound/vless.go:XHTTPDownloadSettings（20 个 tag）。
        # ⚠ 这里**没有** mode / security / network：明文是 tls: false，
        #   安全层用 reality-opts / shadow-tls-opts 等子块表达。
        check_keys(ds, XHTTP_DOWNLOAD_SETTINGS_KEYS, f"{w}.download-settings", r,
                   unknown_is_error=True)
        if isinstance(ds.get("reuse-settings"), dict):
            check_keys(ds["reuse-settings"], XHTTP_REUSE_OPTS,
                       f"{w}.download-settings.reuse-settings", r)
        if "mode" in ds:
            r.err(f"{w}.download-settings", "`mode` 只能写在 xhttp-opts 外层"
                                            "（XHTTPDownloadSettings 没有该字段）")
        if "port" not in ds:
            r.warn(f"{w}.download-settings", "未指定 port，可能下载不下来")


def check_proxies(cfg, r: Report):
    for i, p in enumerate(cfg.get("proxies") or []):
        if not isinstance(p, dict):
            continue
        w = f"proxies[{i}]({p.get('name','?')})"
        t = p.get("type")
        if t not in PROXY_TYPES:
            r.err(w, f"不支持的 proxy 类型 `{t}`")
            continue
        check_keys(p, PROXY.get(t, BASE_PROXY), w, r, owner=t)
        if t in ("vmess",) and "alterId" not in p:
            r.err(w, "vmess 缺少 alterId（必填）")
        if t in ("vmess",) and "cipher" not in p:
            r.err(w, "vmess 缺少 cipher（必填，如 auto）")
        if t == "trojan":
            for bad in ("h2-opts", "http-opts", "xhttp-opts"):
                if bad in p:
                    r.err(w, f"trojan 不支持 `{bad}`（仅支持 grpc / ws）")
        if t in ("socks5",) and ("sni" in p or "servername" in p):
            r.err(w, "socks5 没有 sni/servername 字段（请用 name-cert-verify）")
        if t == "hysteria2" and "masquerade" in p:
            r.err(w, "masquerade 仅 listener 端支持")
        if t == "vmess" and "ws-headers" in p:
            r.err(w, "vmess 不支持 ws-headers（用 ws-opts.headers）")
        if t == "snell":
            _check_snell_common(p, w, r, listener=False)
        elif t == "mieru":
            _check_mieru_common(p, w, r, listener=False)
        elif t == "sudoku":
            _check_sudoku_common(p, w, r, listener=False)
        # 死字段: 内核保留 yaml tag 但代码从不读取, 写了对错都没提示, 功能静默失效
        for k in p:
            if (t, k) in DEAD_FIELDS:
                r.err(w, f"`{k}` 是死字段：内核不读取该键（vless 用的是 ws-opts.headers）")
        for opt in ("ws-opts", "grpc-opts", "http-opts", "h2-opts",
                    "reality-opts", "xhttp-opts"):
            if isinstance(p.get(opt), dict):
                check_keys(p[opt], TRANSPORT_OPTS.get(opt, set()), f"{w}.{opt}", r)
        # xhttp 嵌套结构单独校验
        if isinstance(p.get("xhttp-opts"), dict):
            _check_xhttp_nested(p["xhttp-opts"], f"{w}.xhttp-opts", r)
        # proxy 侧的 mkcp/mekya 子块 —— 对应 adapter/outbound/vmess.go:91-128。
        # 旧生成器在这两块里写过内核不存在的键 (mekya-opts.up/down), 直接 ERROR。
        if isinstance(p.get("mkcp-opts"), dict):
            check_keys(p["mkcp-opts"], MKCP_OPTS_KEYS, f"{w}.mkcp-opts", r,
                       unknown_is_error=True)
        if isinstance(p.get("mekya-opts"), dict):
            ww = f"{w}.mekya-opts"
            check_keys(p["mekya-opts"], MEKYA_OPTS_KEYS, ww, r,
                       unknown_is_error=True)
            if isinstance(p["mekya-opts"].get("kcp"), dict):
                check_keys(p["mekya-opts"]["kcp"], MKCP_OPTS_KEYS, f"{ww}.kcp", r,
                           unknown_is_error=True)


def check_groups(cfg, r: Report):
    for g in cfg.get("proxy-groups") or []:
        if not isinstance(g, dict):
            continue
        w = f"proxy-groups[{g.get('name','?')}]"
        t = g.get("type")
        if t in REMOVED_GROUP_TYPES:
            r.err(w, REMOVED_GROUP_TYPES[t])
            continue
        if t not in GROUP_TYPES:
            r.err(w, f"不支持的分组类型 `{t}`；可用: {', '.join(sorted(GROUP_TYPES))}")
            continue
        check_keys(g, GROUP, w, r, ctx="group")
        if not g.get("proxies") and not g.get("use"):
            r.err(w, "proxies 与 use 至少要有一个")
        ef = g.get("empty-fallback")
        if ef and ef not in {p.get("name") for p in (cfg.get("proxies") or [])
                             if isinstance(p, dict)}:
            r.warn(w, f"empty-fallback=`{ef}` 必须是一个具体节点名，不能是分组名")


def check_providers(cfg, r: Report):
    for name, p in (cfg.get("proxy-providers") or {}).items():
        w = f"proxy-providers[{name}]"
        check_keys(p, PROVIDER, w, r)
        if not isinstance(p.get("type"), (str, type(None))) or not p.get("type"):
            r.err(w, "缺少 type (http / file / inline)")
        if p.get("type") == "http" and not p.get("url") and not p.get("payload"):
            r.err(w, "type: http 需要 url")
        hc = p.get("health-check")
        if isinstance(hc, dict):
            check_keys(hc, HEALTH_CHECK, f"{w}.health-check", r)


def check_rule_providers(cfg, r: Report):
    for name, p in (cfg.get("rule-providers") or {}).items():
        w = f"rule-providers[{name}]"
        check_keys(p, RULE_PROVIDER, w, r)
        t = p.get("type")
        if t and t not in RULE_PROVIDER_TYPES:
            r.err(w, f"不支持的 rule-provider 类型 `{t}`；"
                     f"可用: {', '.join(sorted(RULE_PROVIDER_TYPES))}")
        # inline 型必须有 payload, 否则是空规则集 (规则写了也不匹配任何东西)
        if t == "inline" and not p.get("payload"):
            r.err(w, "type: inline 但没有 payload —— 空规则集不会匹配任何流量")
        if t == "http" and not p.get("url"):
            r.err(w, "type: http 但没有 url")
        if p.get("behavior") not in (None, "domain", "ipcidr", "classical"):
            r.err(w, f"behavior=`{p.get('behavior')}` 无效")


def check_dns(cfg, r: Report):
    d = cfg.get("dns")
    if not isinstance(d, dict):
        return
    check_keys(d, DNS, "dns", r)
    ff = d.get("fallback-filter")
    if isinstance(ff, dict):
        # 已实测: geoip-code 在 v1.19.32 是字符串, 写成列表会硬报错
        if isinstance(ff.get("geoip-code"), list):
            r.err("dns.fallback-filter", "geoip-code 必须是字符串（如 CN），"
                                          "写成列表会导致 YAML 硬报错")
        if "geosite" in ff:
            r.warn("dns.fallback-filter", "geosite 已废弃，建议改用 nameserver-policy")
    em = d.get("enhanced-mode")
    if em and em not in ("fake-ip", "redir-host", "normal"):
        r.err("dns", f"enhanced-mode=`{em}` 无效")
    ca = d.get("cache-algorithm")
    if ca and ca not in ("lru", "arc"):
        r.err("dns", f"cache-algorithm=`{ca}` 无效（lru / arc）")


def check_sniffer(cfg, r: Report):
    s = cfg.get("sniffer")
    if not isinstance(s, dict):
        return
    check_keys(s, SNIFF, "sniffer", r)
    sn = s.get("sniff")
    if isinstance(sn, dict):
        for proto, v in sn.items():
            if str(proto).upper() not in ("HTTP", "TLS", "QUIC"):
                r.err("sniffer.sniff", f"`{proto}` 无效（只能 HTTP / TLS / QUIC）")
            elif isinstance(v, dict):
                check_keys(v, SNIFF_PROTO, f"sniffer.sniff.{proto}", r)


def check_tun(cfg, r: Report):
    t = cfg.get("tun")
    if not isinstance(t, dict):
        return
    check_keys(t, TUN, "tun", r)
    st = t.get("stack")
    if st and str(st).lower() not in TUN_STACKS:
        r.err("tun", f"stack=`{st}` 无效；可用: {', '.join(sorted(TUN_STACKS))}"
                     f"（lwip 已更名为 mips）")


def validate_one(cfg, r: Report, src: str):
    if not isinstance(cfg, dict):
        r.err(src, "顶层不是 map")
        return
    check_keys(cfg, TOP, src, r)
    check_listeners(cfg, r)
    check_proxies(cfg, r)
    check_outbounds(cfg, r)
    check_groups(cfg, r)
    check_providers(cfg, r)
    check_rule_providers(cfg, r)
    check_dns(cfg, r)
    check_sniffer(cfg, r)
    check_tun(cfg, r)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--conf", required=True)
    ap.add_argument("--bin", default="")
    args = ap.parse_args()

    r = Report()
    files = []
    main_f = os.path.join(args.conf, "config.yaml")
    if os.path.isfile(main_f):
        files.append(main_f)
    files += sorted(glob.glob(os.path.join(args.conf, "config.d", "*.yaml")))

    if not files:
        print("[WARN] 没有找到任何配置文件", file=sys.stderr)
        return 0

    for f in files:
        try:
            with open(f, "r", encoding="utf-8") as fh:
                cfg = yaml.safe_load(fh)
        except Exception as e:  # noqa: BLE001
            r.err(os.path.relpath(f), f"YAML 解析失败: {e}")
            continue
        validate_one(cfg, r, os.path.relpath(f))

    for e in r.errors:
        print(f"[ERROR] {e}", file=sys.stderr)
    for w in r.warns:
        print(f"[WARN ] {w}", file=sys.stderr)

    if r.errors:
        print(f"\n严格校验失败: {len(r.errors)} 个错误, {len(r.warns)} 个警告", file=sys.stderr)
        return 1

    if r.warns:
        print(f"\n严格校验通过（{len(r.warns)} 个警告，字段可能被内核静默忽略）",
              file=sys.stderr)
    else:
        print("\n严格校验通过", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())