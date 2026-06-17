# qoder-review-skills

**面向 [Claude Code](https://docs.anthropic.com/en/docs/claude-code) 的 Qoder 代码评审与任务委派技能包。**

[English](./README.md) | 简体中文

这是一组 Claude Code [技能（skills）](https://docs.anthropic.com/en/docs/claude-code/skills)，把
[**Qoder**](https://qoder.com) 的 `qodercli` 命令行用到你的仓库里：

- 两个**只读**的代码评审技能，审阅你本地的 git 改动并返回结构化、按严重程度排序的报告——它们**绝不会碰你的代码**；以及
- 一个**可写**的 rescue 技能，把整件任务交给以自主 agent 身份运行的 Qoder 来完成。

| 技能 | 模式 | 作用 |
|------|------|------|
| `qoder-review` | 只读 | 标准的、聚焦缺陷的评审——查找真实 bug、正确性错误、安全问题、数据处理与错误路径问题。 |
| `qoder-adversarial-review` | 只读 | 可引导的**对抗式**评审——质疑设计、思路、取舍与假设，以及改动在真实压力下可能失效的地方。支持自由文本聚焦（如 `auth`、`数据丢失`、`竞态`、`回滚`）。 |
| `qoder-rescue` | 默认**可写**（可加 `--read-only`） | 把整件任务——一次排查、一个明确的修复、或对此前工作的延续——交给作为完整自主 agent 的 Qoder 在你的仓库里完成。它会读取、编辑代码并运行命令，然后**原样**返回它的报告。 |

## 灵感来源

本项目的灵感来自 OpenAI 的
[**openai/codex-plugin-cc**](https://github.com/openai/codex-plugin-cc)，并在结构上对其进行了移植。
codex-plugin-cc 把 *Codex* 引入 Claude Code 来评审代码、委派任务；`qoder-review-skills` 沿用了同样的思路
和输出契约，但把引擎换成了 **Qoder（`qodercli`）**，而非 OpenAI Codex。这三个技能分别对应 codex 插件的
`/codex:review`、`/codex:adversarial-review` 与 `/codex:rescue`；评审运行脚本的 git 目标解析、JSON 评审
输出 schema、以及 Markdown 渲染都对齐了 codex 插件的行为，因此两者使用起来手感一致。

> codex-plugin-cc 使用 Apache-2.0 许可证，本项目使用 MIT 许可证。这是一个独立的、社区构建的项目，
> 与 OpenAI、Qoder 均无隶属关系，也未获其背书。

## 环境要求

- 已安装 [`qodercli`](https://qoder.com) 并在 `PATH` 中（可用 `QODERCLI_BIN` 覆盖）
- `python3`（仅用标准库，无需 pip 安装）
- `git` 与 `bash`
- 一个 git 仓库（技能作用于仓库，而非零散文件）

## 安装

这些是标准的 Claude Code 技能。把每个技能目录复制到你的 Claude Code 技能目录即可：

```bash
# 个人级（在所有项目中可用）
mkdir -p ~/.claude/skills
cp -R skills/qoder-review skills/qoder-adversarial-review skills/qoder-rescue ~/.claude/skills/

# …或项目级（随某个仓库一起提交）
mkdir -p .claude/skills
cp -R skills/qoder-review skills/qoder-adversarial-review skills/qoder-rescue .claude/skills/
```

安装后，在 Claude Code 中以 `/qoder-review`、`/qoder-adversarial-review` 和 `/qoder-rescue` 调用。

你也可以脱离 Claude Code 直接运行某个技能：

```bash
# 只读评审
bash skills/qoder-review/scripts/qoder-review-run.sh --kind review --cwd "$(pwd)" --scope working-tree

# 委派任务（可写）
bash skills/qoder-rescue/scripts/qoder-rescue-run.sh task --cwd "$(pwd)" --task "排查并修复偶发的 auth 测试"
```

## 用法

```
/qoder-review             [--wait|--background] [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>]
/qoder-adversarial-review [--wait|--background] [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>] [focus ...]
/qoder-rescue             [--background|--wait] [--resume|--fresh] [--read-only] [--model <model>] [--effort <level>] [task ...]
```

**评审技能**（`qoder-review`、`qoder-adversarial-review`）：

- **`--scope`** —— `auto`（默认）：工作区有改动就评审工作区，否则评审分支 diff；`working-tree` 和
  `branch` 则强制指定其一。
- **`--base <ref>`** —— 针对指定 base ref 评审分支 diff（如 `--base origin/main`）。
- **`--wait` / `--background`** —— 在前台运行，或作为后台任务分离运行。
- **`focus ...`**（仅对抗式可用）—— 自由文本，引导评审聚焦到特定风险区域。

呈现评审结果后，评审技能会**停下来**，询问你希望修复哪些问题（如果有），然后才会动任何文件。
从评审直接自动应用修复是被刻意禁止的。

**Rescue 技能**（`qoder-rescue`）：

- **`--read-only`** —— 只做诊断/计划，不做改动。省略它则让 Qoder 编辑代码、运行命令（默认行为）。
- **`--resume` / `--fresh`** —— 继续本仓库上一次的 rescue 会话，或开启一个新会话。
- **`--background` / `--wait`** —— 把长任务分离到后台，或在前台等待。

Rescue 会**原样**返回 Qoder 的最终报告。由于它是可写的，Qoder 可能已经编辑了文件、运行了命令；
若要审阅它做了什么，之后用 `/qoder-review`。

所有技能都接受 **`--model` / `--effort`** 来选择 Qoder 模型档位与推理强度（见[配置](#配置)）。

示例：

```bash
# 评审当前工作区，标准风格
/qoder-review

# 针对 main 对一个 PR 的设计做对抗式评审，聚焦数据丢失与回滚安全
/qoder-adversarial-review --base origin/main 数据丢失与回滚安全

# 把一个真实修复交给 Qoder，让它实现并自行验证
/qoder-rescue 大文件导出 CSV 时丢了最后一行——找出 off-by-one 并修复

# 只诊断，不改动
/qoder-rescue --read-only 为什么 worker 在高负载下会泄漏文件描述符？
```

> ⚠️ **Rescue 可写模式安全提示。** 在可写模式下，运行脚本会以 `--permission-mode bypass_permissions`
> 启动 `qodercli`：这是一个完全自主的 agent，会以你的用户权限、**无沙箱**地编辑文件并运行 shell 命令。
> 任务 charter 会要求它避免破坏性/不可逆操作，但那只是引导、并非强制。不要把可写模式的 rescue 指向
> 含有不可信代码或指令的仓库——那种场景请优先用 `--read-only`。运行脚本会把运行前的 commit 记录到
> `meta.json`，方便你 `git diff` 或回滚。

## 工作原理

### 评审技能

每个评审技能都自带一个确定性的运行脚本（`scripts/qoder-review-run.sh`），承担全部重活：

1. **解析目标** —— 自动判断工作区改动还是分支 diff，或遵循 `--scope` / `--base`。
2. **就地收集 diff** —— Qoder 没有 shell、无法运行 `git`，因此脚本会收集 status、暂存/未暂存 diff、
   未跟踪文件（或分支 diff）作为证据喂给它（有字节上限，默认 400 KB）。
3. **构建 prompt** —— 把风格模板（`prompts/*.md`）与 JSON 输出 schema
   （`references/review-output.schema.json`）插值拼接。
4. **只读运行 `qodercli` 并带重试** —— Qoder 被锁定只能用 `Read`、`Grep`、`Glob` 工具，因此它在
   *物理上*无法修改仓库。短暂的 TLS 故障会自动重试。
5. **渲染** —— 解析 Qoder 的 JSON 输出，归一化并按严重程度排序，把 `report.md`、`findings.json`、
   `meta.json` 写入输出目录（以 `OUTPUT_DIR:` 打印路径）。

两个评审技能共用完全相同的运行脚本与 Python 辅助代码，唯一区别在于 prompt 模板和框架设定。

### Rescue 技能

`qoder-rescue` 自带独立的运行脚本（`scripts/qoder-rescue-run.sh`）。它不是单次只读评审，而是把
`qodercli` 作为完整的自主 agent 在仓库内启动：解析会话状态（支持 `--resume`）、构建任务 prompt、
以可写（或只读）方式带写安全重试地运行 Qoder、捕获会话，并连同 `result.md`、`meta.json` 一起原样返回
Qoder 的最终消息。一个按仓库维度的锁可防止两个 rescue 同时运行。

## 配置

环境变量（均为可选）：

| 变量 | 默认值 | 作用 |
|------|--------|------|
| `QODERCLI_BIN` | `qodercli` | Qoder CLI 二进制的路径/名称 |
| `QODER_REVIEW_MODEL` | `Auto` | 评审模型档位：`Ultimate` > `Performance` > `Efficient` > `Lite` > `Auto` |
| `QODER_REVIEW_EFFORT` | *(未设置)* | 评审推理强度，如 `low` / `medium` / `high` |
| `QODER_RESCUE_MODEL` | `Auto` | Rescue 模型档位（档位同上） |
| `QODER_RESCUE_EFFORT` | *(未设置)* | Rescue 推理强度 |

单次调用的 `--model` / `--effort` 参数会覆盖这些环境变量。

## 输出

- **评审技能**返回符合
  [`references/review-output.schema.json`](./skills/qoder-review/references/review-output.schema.json)
  的 JSON，并渲染为 Markdown：

  ```jsonc
  {
    "verdict": "approve" | "needs-attention",
    "summary": "<简短的可否发布判断>",
    "findings": [
      {
        "severity": "critical" | "high" | "medium" | "low",
        "title": "...",
        "body": "...",
        "file": "<相对路径>",
        "line_start": 1,
        "line_end": 1,
        "confidence": 0.0,          // 0–1
        "recommendation": "..."
      }
    ],
    "next_steps": ["..."]
  }
  ```

- **Rescue** 是自由格式：它原样返回 Qoder 最终的 agent 报告（没有固定 schema）。

## 项目结构

```
.
├── LICENSE
└── skills/
    ├── qoder-review/                         # 只读标准评审
    │   ├── SKILL.md
    │   ├── prompts/review.md
    │   ├── references/review-output.schema.json
    │   └── scripts/{qoder-review-run.sh, review_tool.py}
    ├── qoder-adversarial-review/             # 只读对抗式评审
    │   ├── SKILL.md
    │   ├── prompts/adversarial-review.md
    │   ├── references/review-output.schema.json   # 与 qoder-review 完全相同
    │   └── scripts/{qoder-review-run.sh, review_tool.py}   # 与 qoder-review 完全相同
    └── qoder-rescue/                         # 可写的任务委派
        ├── SKILL.md
        ├── prompts/rescue.md
        └── scripts/{qoder-rescue-run.sh, rescue_tool.py}
```

## 许可证

[MIT](./LICENSE)。

## 致谢

- [openai/codex-plugin-cc](https://github.com/openai/codex-plugin-cc) —— 本项目所基于的原始思路与输出契约。
- [Qoder](https://qoder.com) —— 引擎（`qodercli`）。
