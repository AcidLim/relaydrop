# RelayDrop 服务端镜像：Go 单二进制（纯 Go SQLite，无需 CGO）。
# 构建上下文是仓库根目录（见 docker-compose.yml 的 build.context），
# 因此 COPY 路径以仓库根为基准。
FROM golang:1.23-alpine AS build
WORKDIR /src
# 先只拷依赖清单，利用层缓存：依赖没变时不重新下载。
COPY server/go.mod server/go.sum ./server/
RUN cd server && go mod download
COPY server/ ./server/
RUN cd server \
    && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" \
        -o /out/relaydrop-server ./cmd/relaydrop-server \
    && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" \
        -o /out/relaydrop-cli ./cmd/relaydrop-cli

FROM alpine:3.20
# busybox 自带 wget，健康检查用它请求 /api/v1/server-info。
RUN addgroup -S relaydrop && adduser -S -G relaydrop -H relaydrop \
    && mkdir -p /data && chown relaydrop:relaydrop /data
COPY --from=build /out/relaydrop-server /usr/local/bin/relaydrop-server
COPY --from=build /out/relaydrop-cli /usr/local/bin/relaydrop-cli
# 数据目录固定 /data：SQLite（relaydrop.db）+ 暂存文件（staging/）都在里面，
# 用卷挂载持久化。serve 与 user add 共用这一配置，不会写到两个地方。
ENV RELAYDROP_ADDR=:8080 \
    RELAYDROP_DATA_DIR=/data
USER relaydrop
VOLUME ["/data"]
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD wget -q -O /dev/null http://127.0.0.1:8080/api/v1/server-info || exit 1
ENTRYPOINT ["relaydrop-server"]
CMD ["serve"]
