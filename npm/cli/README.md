# @atelier-cj/cli

Atelier —— 纯仓颉实现的可嵌入 Agent Harness 的终端 CLI。

## 安装

```sh
npm install -g @atelier-cj/cli
atelier --version
```

npm 会按当前平台自动装上对应的二进制包：

- `@atelier-cj/cli-linux-x64`
- `@atelier-cj/cli-darwin-arm64`
- `@atelier-cj/cli-win32-x64`

源码与文档：[github.com/atelier-cj/atelier](https://github.com/atelier-cj/atelier)。

## 常用命令

```sh
atelier                      # 交互式 TUI
atelier run "你好"           # 单次运行
atelier --model <id> run ... # 覆盖模型（同时切到 default provider）
atelier serve                # HTTP 服务
atelier acp                  # ACP v1 Agent（stdio）
atelier a2a                  # A2A v1 Agent（HTTP）
```

需要已存在的 `~/.atelier.toml`（agent / provider 配置）；环境变量 `OPENAI_API_KEY`、
`OPENAI_BASE_URL`、`OPENAI_MODEL` 可作为 default provider 的兜底。
