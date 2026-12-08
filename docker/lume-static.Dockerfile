# syntax=docker/dockerfile:1
#
# 产出仓库自带的 lume-0.15.3-amd64：musl 静态 + 静态 OpenSSL + 静态 sqlite。
#
# 为什么不用 debian/glibc 静态：静态 glibc 的 getaddrinfo/dlopen 依赖运行时 NSS 与
# 编译期写死的 OPENSSLDIR（debian 为 /usr/lib/ssl），与 Alpine 生产镜像的
# /etc/ssl/certs 不一致，HTTPS 会 TLS handshake failed。用 Alpine 原生 musl 构建则
# 编译期 OPENSSLDIR 就是 /etc/ssl/certs，Alpine 生产与 Debian/Ubuntu CI runner
# 同时可用，且不依赖 runner 的 loader。
#
# 用法（在 lume 0.15.3 源码树根目录执行，需 --platform 交叉到 amd64）：
#   docker build -f docker/lume-static.Dockerfile --platform linux/amd64 \
#     -t lume-static:0.15.3-amd64 .
#   docker create --name lume-tmp lume-static:0.15.3-amd64 /usr/local/bin/lume
#   docker cp lume-tmp:/usr/local/bin/lume ./lume-0.15.3-amd64 && docker rm -f lume-tmp
#
# 注意：Alpine 3.20 的 sqlite-dev 只给 .so，静态库在独立包 sqlite-static；
# musl 的 crypt 内建在 libc，无需 -lcrypt（Alpine 也没有 libcrypt）。

FROM alpine:3.20 AS lume-build
RUN apk add --no-cache build-base musl-dev make m4 pkgconf \
    sqlite-dev sqlite-static openssl-dev openssl-libs-static \
    zlib-dev zlib-static xz-dev xz-static zstd-dev zstd-static \
    brotli-dev brotli-static
WORKDIR /build/lume
COPY agent-httpd/ agent-httpd/
COPY . .
RUN rm -rf agent-httpd/bin agent-httpd/build && make all \
      OPENSSL_PREFIX=/usr \
      CFLAGS_EXTRA="-D_GNU_SOURCE -DHAVE_CRYPT -DHAVE_CRYPT_H -ffunction-sections -fdata-sections -Wno-format-truncation -Wno-stringop-truncation" \
      LDFLAGS_EXTRA="-lm -static -Wl,--gc-sections"
RUN ls -la bin/lume && strings bin/lume | grep -qm1 SSL_new && echo "SSL linked (static, musl)"
# strip 调试符号：21.5 MB → 6.6 MB，功能不变。
RUN strip bin/lume && ls -la bin/lume

FROM scratch
COPY --from=lume-build /build/lume/bin/lume /usr/local/bin/lume
