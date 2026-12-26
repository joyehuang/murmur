<div align="center">
  <img src="Murmur/Assets.xcassets/AppIcon.appiconset/256-mac.png" width="112" alt="Murmur 图标" />
  <h1>Murmur</h1>
  <h3>随口一句，直达你的 Agent</h3>
  <p>开源的 macOS 语音输入。要写的话，落在光标处；<br />冒出来的念头，收进碎碎念，再送到你自己的 Personal Agent 那里。</p>
  <p>
    <a href="https://murmur.joyehuang.dev"><b>murmur.joyehuang.dev</b></a> ·
    <a href="AGENT_INSTALL.md">让 Agent 帮你装</a> ·
    <a href="#install">从源码安装</a> ·
    <a href="#privacy">隐私</a> ·
    <a href="README.en.md">English</a>
  </p>
  <p><sub>Apple 芯片 Mac · macOS 15 或更高 · GPL v3 · 没有账号，没有遥测</sub></p>
</div>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.webp" />
  <img src="docs/images/hero-light.webp" alt="写代码时冒出一个念头，点气泡收进碎碎念，再经 Webhook 送到你的 Agent，编辑器里一字未动" />
</picture>
<p align="center"><sub>流程示意，Agent 的回复取决于你自己的 Agent。<a href="https://murmur.joyehuang.dev">在官网试试可以点的版本</a></sub></p>

## 随口一句，直达你的 Personal Agent

写代码写到一半，忽然想到别的事。录音时点一下气泡，这句话就进碎碎念，不会粘到光标处。

碎碎念存在本机的 SQLite 里，断网也能搜。想让 Agent 接手，有三种出口：

| 出口 | 适合 | 什么时候送出 | 需要本地服务 |
| --- | --- | --- | --- |
| **Markdown** | Obsidian 或任何笔记目录，每天一个文件，或全写进一个 | 每条新碎碎念 | 否 |
| **Webhook** | n8n、Zapier 或你自己的接口，支持 Bearer Token 和自定义 Header | 每条新碎碎念 | 否 |
| **SSH 或本地命令** | 直接运行你的脚本，在这台 Mac 或另一台机器上 | 你点「发给 Agent」时 | 是 |

<img src="docs/images/integrations.webp" alt="Murmur 设置页：Webhook 地址、Bearer Token、自定义 Header 和发送测试" />

**Agent 也能反过来教 Murmur。** 它知道你在做什么项目，看得出哪个词听错了。让它把正确写法写回本地服务，下一次听写就用得上：

```bash
curl http://127.0.0.1:8765/v1/lexicon/learn \
  -H 'Content-Type: application/json' \
  -d '{"wrong": "REPL", "right": "repo"}'
```

**它也能自己来查。** 在 `server` 目录运行 `./murmur-mcp install`，Claude Code、Codex、Cursor 和 Pi 就能通过 MCP 搜索碎碎念、查看最近的听写、教 Murmur 认词。先加 `--dry-run` 可以只看会改哪些文件。

还可以[在粘贴前跑一段自己的脚本](server/README.md#your-own-script-before-pasting)，或者[让 Agent 主动问你](integrations/README.md)：Agent 干完活或要权限时，屏幕顶部会出现它的问题，按住录音快捷键说出回答就行。它不出声，也不抢焦点。

想让 Agent 知道“查一下这个报错”里的“这个”指什么，可以在 **设置 → 上下文与 Agent** 打开 **附带选中和复制的文字**（默认关闭）。选中的文字，以及开口前 3 秒内或说话时复制的内容，会用来核对写法，并随碎碎念一起保存和送出。

<details>
<summary><b>接入细节：Webhook 请求体与命令脚本</b></summary>

在 **设置 → 碎碎念与导出集成** 里打开出口。Webhook 会收到下面的 JSON，返回任意 2xx 就算送达：

```json
{
  "id": "m_20261225_143200_a1b2",
  "text": "周报也许可以直接从碎碎念里生成",
  "created_at": "2026-12-25T14:32:00+11:00",
  "device": "mac",
  "tag": "想法",
  "tags": ["想法"],
  "source": "voice",
  "active_app": "Zed",
  "event": "murmur.created"
}
```

标签有 `想法`、`待办`、`疑问`、`情绪` 和 `日常`。

SSH 或本地命令从标准输入读一个 JSON。把下面这段存成 `~/bin/murmur-ingest.py` 就能开始用：

```python
#!/usr/bin/env python3
import json, pathlib, sys

murmur = json.load(sys.stdin)
if not murmur.get("dry_run"):  # 「测试连接」会带上 dry_run
    with open(pathlib.Path.home() / "murmurs-inbox.txt", "a") as inbox:
        inbox.write(murmur["text"] + "\n")
print(json.dumps({"ok": True}))
```

命令填 `python3 ~/bin/murmur-ingest.py`。走 SSH 时再填 `user@host`，需要能用密钥免密登录。这些选项也可以用[环境变量](server/README.md#murmurs-export)设置。

</details>

## Decision Model 先判断，再动笔

本地服务把判断交给专门的决策模型 `gemini-decision-2`。它不生成文字，输出 token 为零，一次约 200–350 ms。

- **哪些话值得留下。** 普通听写里像念头的句子会自动收进碎碎念，「好的」「测试一下」和残句会跳过。你点过气泡的，一定留下。
- **这句话该改多少。** 看有没有改口、有多乱、你在哪个 App 里，再选 `light`（改错字）、`medium`（去口头禅、理顺）或 `restructure`（按意思重组）。
- **拿不准时不多等。** 在中度和重组之间模糊时，两档并行预跑，判断一到就取对应的那份。超时则按本地规则走。
- **标点随你。** 默认的 `casual` 不加句末句号，像平时发消息；也可以换成 `formal`。
- **只改稿，不抢答。** 口述的内容可能正好是一句指令。它会被单独标记为待校对的原文，并要求模型不回答、不照做。

决策模型需要你自己的 `GEMINI_API_KEY`。不填也能用：润色档位按本地规则选，碎碎念的去留改由润色模型判断；两个密钥都没有时，只用本地规则。

## 54 秒的话，0.78 秒认完

本地服务用 MLX 运行 6-bit 量化的 Cohere Transcribe 2.0，启动时就载入并预热。在一台 M5 Pro MacBook Pro 上实测：

| 录音长度 | 识别耗时（中位数） | 相对说话速度 |
| ---: | ---: | ---: |
| 4.5 秒 | **98 ms** | 46× |
| 11.5 秒 | **248 ms** | 46× |
| 24.7 秒 | **445 ms** | 56× |
| 54.0 秒 | **780 ms** | 69× |

载入模型 **0.68 秒**，常驻内存 **2.09 GiB**，闲置一小时自动释放。边说边识别，松手时大多已经认完。

<sub>测于 2026 年 12 月 25 日，24 GB 内存，macOS 27.3.1。系统合成的中文语音，模型已载入，每段连测 12 次，不含润色。载入时间是 34 次启动的中位数，最慢一次 9.2 秒。开启云端润色还要等模型回复。</sub>

没有 Apple 芯片或内存紧张时，`server/murmur-asr cloud` 让本地服务改用云端的同一个模型，词典和润色照常。

不想装 Python 服务，也可以在 App 里用 Whisper、Parakeet 等内置本地模型，或填自己的密钥接云端服务。

## 不用先教，它看得到你在看什么

- **当前窗口与选区。** 代码符号、人名和产品名最容易听错。润色时会参考窗口里的文字、光标前后和你选中的那一段，把 `use the bounce` 写成 `useDebounce`。
- **自学习词典。** 你改掉粘贴出来的错词，本地服务就记下这一对。把握够了直接替换，拿不准的看语境再定。

<img src="docs/images/dictionary.webp" alt="自学习词典：REPL 和 rep 总是替换为 repo，置信度 98% 和 93%" />

读取窗口文字需要屏幕录制权限，据此改词需要开启润色。两样都是可选的。

外放声音时也能听写：回声消除会从你的录音里去掉 Mac 正在播放的内容。

<a name="privacy"></a>

## 什么会离开你的 Mac

没有账号，没有遥测，也不检查更新。默认都留在本机，只有你打开下面这些，内容才会发出去。

| 内容 | 平时在哪 | 什么时候会发出去 |
| --- | --- | --- |
| **录音** | 本机，随历史保存 | 你选了云端语音服务，或用 `murmur-asr cloud` 把本地服务切到云端识别 |
| **听写的文字** | 本机 | 你开启了云端润色，或给本地服务填了 `POLISH_API_KEY` 或 `GEMINI_API_KEY`。决策模型会收到文字和当前 App 的名称 |
| **窗口与选区文字** | 在本机识别，本地服务不保存；随碎碎念一起提交的选区和剪贴板除外 | 开启云端润色时，相关部分可能一并发出，供它参考 |
| **选中和复制的文字** | 默认不附带。打开后随碎碎念保存 | 你打开了 **附带选中和复制的文字**，并开启了云端润色，或把碎碎念送往 Webhook、Agent。密码框和标为私密的内容不读取 |
| **碎碎念** | 本机的 SQLite | 你开启了 Webhook，或把它发给 SSH 上的 Agent。润色和分类时与听写相同 |
| **MCP 查到的内容** | 本机 | 你给 Agent 装了 MCP。它查到的碎碎念和听写会发给它的模型服务商 |
| **API 密钥** | 钥匙串。`make local` 构建的版本存在只有你能读的文件里 | 只发给对应的服务商 |

- App 的数据在 `~/Library/Application Support`，本地服务的数据在 `~/personal-input`。服务运行时，Webhook 的 Token 也会存进 `~/personal-input/settings.json`。
- `SPECULATIVE_POLISH=1`（默认关闭）会在你停顿时提前润色，所以之后取消的录音，文字可能已经发出。
- 如果配置了[第二台服务器](server/README.md#second-server)，本机会从那里拉取 iPhone 碎碎念，并把你的词典推送过去。
- 本地服务没有登录，只监听 `127.0.0.1`。要对外开放，请先在前面加上认证。

<a name="install"></a>

## 从源码安装

目前还没有打包好的安装包，需要自己构建。

**你需要：** Apple 芯片的 Mac、macOS 15 或更高、Xcode（Swift 6.2 或更高）、Git 和 CMake。本地服务另需 Python 3.13。

### 让你的 Agent 帮你装

把下面这句话直接贴给 Claude Code、Codex、Cursor 或 Pi，它会按 [AGENT_INSTALL.md](AGENT_INSTALL.md) 自动检查环境、构建 App 和可选本地服务，并在需要你本人点击 macOS 权限弹窗时停下来通知你：

```text
请按 https://raw.githubusercontent.com/joyehuang/murmur/main/AGENT_INSTALL.md 帮我在这台 Mac 上安装并验证 Murmur，遇到需要我手动授权或填写 API Key 的步骤停下来告诉我。
```

### 1. 手动构建 App

```bash
git clone https://github.com/joyehuang/murmur.git
cd murmur
make local
open ~/Downloads/Murmur.app
```

第一次会编译 whisper.cpp，要等一阵子。签名、自定义 Bundle ID 和用 Xcode 构建，见 [BUILDING.md](BUILDING.md)。

首次打开时，引导会帮你授权、选择语音模型，再试一次听写和碎碎念。以后可以在**设置 → 新手引导**里重新打开。

<p align="center"><img src="docs/images/try-it.webp" width="680" alt="首次引导：按右 Option 键听写，或点气泡存一条碎碎念" /></p>

### 2. 启动本地服务（可选）

不装也能用 App。装了才有 Cohere Transcribe、决策模型路由、自学习词典和自动收录碎碎念。

```bash
cd server
python3.13 -m venv .venv
.venv/bin/pip install -r requirements.txt
cp .env.example .env     # 填写下表里的密钥
./install-service.sh     # 登录时自动启动；只想临时运行就用 ./run.sh
```

| `.env` 里的变量 | 作用 |
| --- | --- |
| `POLISH_API_KEY` | 开启润色。默认接 DeepSeek，可用 `POLISH_API_URL` 换成任何兼容 OpenAI 的接口 |
| `GEMINI_API_KEY` | 开启 `gemini-decision-2` 路由和碎碎念判断 |

都不填也能识别，只是不润色。然后在新手引导里选择**本机 Murmur 服务**，端口保持 8765。语音模型会在第一次用到时从 Hugging Face 下载。

个人词汇、全部设置和第二台服务器，见 [server/README.md](server/README.md)。

<a name="windows"></a>

## 只支持 Apple 芯片的 Mac，欢迎移植 Windows

App 用 macOS 原生框架写成，本地识别靠 MLX 加速，所以目前没有 Windows 版。

不过 App 和后端是分开的，识别、润色和碎碎念都有各自的 HTTP 接口。如果你用 Windows 又感兴趣，欢迎基于这套架构做一个：客户端重写，识别换成 Windows 上能跑的引擎，其余接口可以沿用。动手前[开个 issue](https://github.com/joyehuang/murmur/issues) 聊聊。

## 代码在哪

```text
 Murmur.app（Swift）                    server/（Python，可选，127.0.0.1:8765）
 录音 → 回声消除 ──── 音频 + 上下文 ───▶ Cohere Transcribe（MLX）
                                        → 决策模型选档 → 润色
 粘贴到光标处 ◀──────── 文字 ───────────
 你的修改 ────────────────────────────▶ 自学习词典（SQLite）◀── 你的 Agent
 碎碎念（SQLite）◀────────────────────▶ 碎碎念存储与去留判断
   └─▶ Markdown / Webhook                 └─▶ SSH / 本地命令 ──▶ 你的 Agent
```

| 路径 | 内容 |
| --- | --- |
| `Murmur/Features` | 每个功能一个目录：录音、碎碎念、词典、模式、历史等 |
| `Murmur/Infrastructure` | 音频采集与回声消除、服务商、存储、钥匙串 |
| `RefineXPC`、`Shared` | 在独立进程里运行的本机润色模型 |
| `server` | 语音识别、润色、词典和碎碎念接口，以及 MCP |
| `integrations` | Claude Code 和 Pi 的 Hook 示例 |

欢迎反馈问题和提交 PR，先看一眼 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 致谢与许可

Murmur 改自 Prakash Joshi Pax 的 [VoiceInk](https://github.com/Beingpax/VoiceInk)，于 2026 年 12 月从提交 `5cf884d` 分出。它是独立项目，与原作者无隶属或背书关系，遇到问题请在这里反馈。

与 VoiceInk 一样，Murmur 以 [GNU GPL v3.0](LICENSE) 发布。改动和第三方组件列在 [NOTICE.md](NOTICE.md)。
