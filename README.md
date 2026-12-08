# 答题助手 · 屏幕识别 + AI 作答

一个 Windows 小工具：按下热键 → 截取题目区域 → OCR 识别 → 问大模型 → 把答案打在命令行窗口里。

面向的场景是**练习/自测平台**（自己核对答案、刷题时不想手打）。不用于任何受监考的考试。

```
按下 Ctrl+Alt+V
   ↓
截取你框好的题目区域（RapidOCR 识别，中文/代码都准）
   ↓
问 DeepSeek：这道题选什么
   ↓
命令行里打出：
============================================
   答案 :  B
============================================
```

## 特点

- **框一次区域**：启动时鼠标拖个框，之后每次都只抓这块，速度快、不会被界面按钮干扰
- **中文识别用 RapidOCR**（PaddleOCR 的 ONNX 版）：实测同一张 10pt 界面图，Windows 自带 OCR 字符错误率 53~86%，RapidOCR 是 0%
- **代码题也认得准**：2 倍放大后 `void f(STU *a, STU *b) { *b = *a; }` 能完整识别
- **只出答案**（默认）：不点击、不输入、不动鼠标，你自己看着选
- **可切自动作答**：把 `answerOnly` 设成 `false`，选择题会自动点对应选项

## 快速开始

1. 准备 Python 和 OCR 依赖（只需一次）。自动版：

   ```powershell
   powershell -ExecutionPolicy Bypass -File tools\setup-python.ps1 -Install
   ```

   它会自己找 Python；一个都没装就先装 Python，然后装依赖。手动版就是：

   ```powershell
   pip install rapidocr-onnxruntime
   ```

2. 复制配置并填上你的 DeepSeek Key：

   ```powershell
   copy tools\config.example.json tools\config.json
   ```

   然后把 `apiKey` 换成你自己的（[platform.deepseek.com](https://platform.deepseek.com/) → API Keys）。

3. 测一下 Key：

   ```powershell
   powershell -ExecutionPolicy Bypass -File tools\test-key.ps1
   ```

4. 双击 `tools\run-answer-auto.cmd` 启动。

   启动后 3 秒内点一下答题窗口，然后拖框圈住「题目 + 选项」。

5. 每题按 `Ctrl+Alt+V`，答案打在窗口里。

## 快捷键

| 键 | 作用 |
|---|---|
| `Ctrl+Alt+V` | 截屏 → 识别 → 出答案（被占用时自动降到 B / N / F9 / F10） |
| `Ctrl+Alt+R` | 重新框选区域（窗口挪了、换题型时用） |
| `Ctrl+Alt+Q` | 退出 |

## 目录

```
tools/
  answer-auto.ps1        主程序
  ocr_daemon.py          RapidOCR 常驻进程（自动拉起）
  run-answer-auto.cmd    启动器
  config.example.json    配置模板
  test-key.ps1           测 API Key
  diagnose.ps1           诊断：抓的是哪个窗口、OCR 读到了什么
  fix-input.ps1          键盘卡住时急救
  fix-touchpad.ps1       鼠标卡住时急救
  使用文档.md             详细使用说明
  README.md              技术细节与实现说明
```

详细的用法看 [tools/使用文档.md](tools/使用文档.md)，实现原理看 [tools/README.md](tools/README.md)。

## 注意

- `config.json` 里有你的 API Key，**已经在 `.gitignore` 里，不会被提交**
- 只在练习平台上用，别拿去应付考试
- 平台若以管理员身份运行，本工具也要用管理员权限启动，否则输入会被系统拦截
