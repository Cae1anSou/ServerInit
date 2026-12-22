# ServerInit

ServerInit 是一个面向新 Debian、Ubuntu 和 Fedora 服务器的初始化脚本。它把常见开发环境的第一轮准备工作收进一个可重复执行的入口里，包括基础命令行工具、Zsh、Oh My Zsh、Powerlevel10k、常用 Zsh 插件、Node.js、npm、pnpm、Python、uv、Java、Go、Rust 和 Docker。

这个项目的目标不是替代 Ansible、cloud-init 或完整的 dotfiles 系统，而是解决“刚拿到一台干净服务器，先把个人常用开发工具装好”的问题。脚本默认尽量保持幂等：已经存在的工具会复用或更新，Zsh 配置会写入单独的 `~/.server-init.zsh`，现有 `.zshrc` 会在修改前备份。

## 快速开始

在新服务器上执行：

```bash
git clone https://github.com/Cae1anSou/ServerInit.git
cd ServerInit
bash scripts/server-init.sh
```

如果你还没有把这个目录放到 Git 仓库里，也可以直接把 `scripts/server-init.sh` 上传到服务器后执行。

默认会初始化当前用户。如果你是以 `root` 登录服务器，但想配置一个普通用户，可以指定：

```bash
bash scripts/server-init.sh --user ubuntu
```

脚本默认会尝试把目标用户的默认 shell 改成 Zsh。Docker 安装后会把目标用户加入 `docker` 组，这一步通常需要重新登录 SSH 后才会生效。

## 模块选择

默认模块是：

```text
base,shell,node,python,java,go,rust,docker
```

只安装某几类工具：

```bash
bash scripts/server-init.sh --only base,shell,node,docker
```

跳过某些模块：

```bash
bash scripts/server-init.sh --skip java,go
```

如果你已经有复杂的 `.zshrc`，建议先不要替换它。脚本默认只会追加一段 source 逻辑。如果你希望生成一个更干净的托管 `.zshrc`，可以显式开启：

```bash
SERVER_INIT_REPLACE_ZSHRC=1 bash scripts/server-init.sh --only shell
```

## 可配置项

可以通过环境变量调整版本和行为：

```bash
SERVER_INIT_MODULES=base,shell,node,python,java,go,rust,docker
SERVER_INIT_SKIP_MODULES=
SERVER_INIT_USER=ubuntu
SERVER_INIT_REPLACE_ZSHRC=0
SERVER_INIT_SKIP_CHSH=0
SERVER_INIT_JAVA_PACKAGE=
SERVER_INIT_GO_VERSION=
SERVER_INIT_PYTHON_VERSION=system
SERVER_INIT_APT_RETRIES=3
SERVER_INIT_APT_TIMEOUT=30
SERVER_INIT_DNF_RETRIES=3
SERVER_INIT_DNF_TIMEOUT=30
```

`SERVER_INIT_GO_VERSION` 留空时会从 Go 官方下载接口解析最新稳定版。`SERVER_INIT_PYTHON_VERSION` 默认为 `system`，表示安装系统包里的 Python 基础组件，同时安装 `uv`；如果设置为 `3.13` 这类具体版本，脚本会额外用 `uv python install` 安装对应版本。`SERVER_INIT_JAVA_PACKAGE` 不设置时会按发行版选择默认 JDK：Debian/Ubuntu 优先使用 `openjdk-21-jdk`（若源中不可用则回退到 `default-jdk`），Fedora 依次探测 `java-21-openjdk-devel`、`java-25-openjdk-devel`、`java-latest-openjdk-devel`。

## Zsh 配置

脚本会安装 Oh My Zsh、Powerlevel10k，并启用下面这些插件：

```zsh
plugins=(git z sudo zsh-completions fzf-tab zsh-autosuggestions zsh-syntax-highlighting)
```

Powerlevel10k 会写入一个简洁的非交互配置，避免新 shell 第一次启动时进入向导。你以后仍然可以运行 `p10k configure` 重新生成自己的主题配置。

## 平台边界

当前脚本面向 Debian/Ubuntu/Fedora 服务器。Debian 和 Ubuntu 使用 apt，Fedora 使用 dnf。macOS、Arch、RHEL、Alpine 以及 Windows/WSL 的适配还没有实现。

TODO: 增加 cloud-init 模板，方便在云厂商创建实例时直接作为 user-data 注入。

TODO: 增加更多发行版适配，至少覆盖 RHEL 和 Arch。
