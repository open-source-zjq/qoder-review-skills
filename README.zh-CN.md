# qoder-review-skills

**面向 [Claude Code](https://docs.anthropic.com/en/docs/claude-code) 的 Qoder 代码评审技能包。**

[English](./README.md) | 简体中文

这是一组 Claude Code [技能（skills）](https://docs.anthropic.com/en/docs/claude-code/skills)，通过
[**Qoder**](https://qoder.com) 的 `qodercli` 命令行来跑代码评审。你把技能指向本地 git 改动，它会以
**只读**方式驱动 Qoder 审阅 diff，并返回一份结构化、按严重程度排序的报告。它**绝不会改你的代码**。

包含两种评审风格：

| 技能 | 作用 | 是否支持聚焦文本 |
|------|------|------------------|
| `qoder-review` | 标准的、聚焦缺陷的评审 —— 查找真实 bug、正确性错误、安全问题、数据处理与错误路径问题。 | 否 |
| `qoder-adversarial-review` | 可引导的**对抗式**评审 —— 质疑设计、实现思路、取舍与假设，以及改动在真实压力下可能失效的地方。 | 是（如 `auth`、`数据丢失`、`竞态`、`回滚`） |

## 灵感来源

本项目的灵感来自 OpenAI 的
[**openai/codex-plugin-cc**](https://github.com/openai/codex-plugin-cc)，并在结构上对其进行了移植。
codex-plugin-cc 把 *Codex* 引入 Claude Code 来评审代码、委派任务；`qoder-review-skills` 沿用了同样的思路
和同样的输出契约，但把引擎换成了 **Qoder（`qodercli`）**，而非 OpenAI Codex。运行脚本的 git 目标解析、
JSON 评审输出 schema、以及 Markdown 渲染都对齐了 codex 插件的行为，因此两者使用起来手感一致。

> codex-plugin-cc 使用 Apache-2.0 许可证，本项目使用 MIT 许可证。这是一个独立的、社区构建的项目，
> 与 OpenAI、Qoder 均无隶属关系，也未获其背书。

## 环境要求

- 已安装 [`qodercli`](https://qoder.com) 并在 `PATH` 中（可用 `QODERCLI_BIN` 覆盖）
- `python3`（仅用标准库，无需 pip 安装）
- `git` 与 `bash`
- 一个 git 仓库（技能评审的是 diff，而非零散文件）

## 安装

这些是标准的 Claude Code 技能。把每个技能目录复制到你的 Claude Code 技能目录即可：

```bash
# 个人级（在所有项目中可用）
mkdir -p ~/.claude/skills
cp -R skills/qoder-review ~/.claude/skills/
cp -R skills/qoder-adversarial-review ~/.claude/skills/

# …或项目级（随某个仓库一起提交）
mkdir -p .claude/skills
cp -R skills/qoder-review skills/qoder-adversarial-review .claude/skills/
```

安装后，在 Claude Code 中以 `/qoder-review` 和 `/qoder-adversarial-review` 调用。

你也可以脱离 Claude Code 直接运行评审：

```bash
bash skills/qoder-review/scripts/qoder-review-run.sh --kind review --cwd "$(pwd)" --scope working-tree
```

## 用法

```
/qoder-review            [--wait|--background] [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>]
/qoder-adversarial-review [--wait|--background] [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>] [focus ...]
```

- **`--scope`** —— `auto`（默认）：工作区有改动就评审工作区，否则评审分支 diff；`working-tree` 和
  `branch` 则强制指定其一。
- **`--base <ref>`** —— 针对指定 base ref 评审分支 diff（如 `--base origin/main`）。
- **`--wait` / `--background`** —— 在前台运行，或作为后台任务分离运行。
- **`--model` / `--effort`** —— 选择 Qoder 模型档位与推理强度（见「配置」）。
- **`focus ...`**（仅对抗式可用）—— 自由文本，引导评审聚焦到特定风险区域。

示例：

```bash
# 评审当前工作区，标准风格
/qoder-review

# 针对 main 对一个 PR 的设计做对抗式评审，聚焦数据丢失与回滚安全
/qoder-adversarial-review --base origin/main 数据丢失与回滚安全
```

呈现评审结果后，技能会**停下来**，询问你希望修复哪些问题（如果有），然后才会动任何文件。
从评审直接自动应用修复是被刻意禁止的。

## 工作原理

每个技能都自带一个确定性的运行脚本（`scripts/qoder-review-run.sh`），承担全部重活：

1. **解析目标** —— 自动判断工作区改动还是分支 diff，或遵循 `--scope` / `--base`。
2. **就地收集 diff** —— Qoder 没有 shell、无法运行 `git`，因此脚本会收集 status、暂存/未暂存 diff、
   未跟踪文件（或分支 diff）作为证据喂给它（有字节上限，默认 400 KB）。
3. **构建 prompt** —— 把风格模板（`prompts/*.md`）与 JSON 输出 schema
   （`references/review-output.schema.json`）插值拼接。
4. **只读运行 `qodercli` 并带重试** —— Qoder 被锁定只能用 `Read`、`Grep`、`Glob` 工具，因此它在
   *物理上*无法修改仓库。短暂的 TLS 故障会自动重试。
5. **渲染** —— 解析 Qoder 的 JSON 输出，归一化并按严重程度排序，把 `report.md`、`findings.json`、
   `meta.json` 写入输出目录（以 `OUTPUT_DIR:` 打印路径）。

两个技能共用完全相同的运行脚本与 Python 辅助代码，唯一区别在于 prompt 模板和框架设定。

## 配置

环境变量（均为可选）：

| 变量 | 默认值 | 作用 |
|------|--------|------|
| `QODERCLI_BIN` | `qodercli` | Qoder CLI 二进制的路径/名称 |
| `QODER_REVIEW_MODEL` | `Auto` | 模型档位：`Ultimate` > `Performance` > `Efficient` > `Lite` > `Auto` |
| `QODER_REVIEW_EFFORT` | *(未设置)* | 推理强度，如 `low` / `medium` / `high` |

单次调用的 `--model` / `--effort` 参数会覆盖这些环境变量。

## 输出 schema

评审始终返回符合
[`references/review-output.schema.json`](./skills/qoder-review/references/review-output.schema.json)
的 JSON：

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

## 项目结构

```
.
├── LICENSE
└── skills/
    ├── qoder-review/
    │   ├── SKILL.md                          # 技能定义 + 使用契约
    │   ├── prompts/review.md                 # 标准评审 prompt 模板
    │   ├── references/review-output.schema.json
    │   └── scripts/
    │       ├── qoder-review-run.sh           # 确定性运行脚本
    │       └── review_tool.py                # 构建 prompt / 校验输出 / 渲染
    └── qoder-adversarial-review/             # 结构相同，对抗式 prompt
```

## 许可证

[MIT](./LICENSE)。

## 致谢

- [openai/codex-plugin-cc](https://github.com/openai/codex-plugin-cc) —— 本项目所基于的原始思路与输出契约。
- [Qoder](https://qoder.com) —— 评审引擎（`qodercli`）。
