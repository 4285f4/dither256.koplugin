# KOReader 256阶灰度抖动插件

通过 Floyd-Steinberg 误差扩散算法，将 256 阶灰度图片转换为 16 阶灰度显示，优化墨水屏设备的图片显示效果。

## 功能特性

- **Floyd-Steinberg 抖动算法** - 业界标准的误差扩散算法，效果优秀
- **实时处理** - 通过 hook `_updateWindow` 在每次屏幕刷新时自动应用
- **设置保存** - 启用/禁用状态自动保存，重启后保持
- **低开销** - 直接操作 blitbuffer，性能影响小

## 安装方法

### 手动安装

1. 将 `dither256.koplugin` 文件夹复制到 KOReader 的 `plugins` 目录
2. 重启 KOReader
3. 在主菜单 → 工具 → 更多工具 中找到 "256阶灰度抖动"
4. 启用抖动开关

### 目录结构

```
koreader/
└── plugins/
    └── dither256.koplugin/
        ├── _meta.lua          # 插件元数据
        ├── main.lua           # 主逻辑
        ├── localize.lua       # 运行时翻译加载
        ├── locales/           # 源码 .po 翻译文件（英文 msgid）
        │   ├── en.po
        │   └── zh_CN.po
        └── l10n/              # 编译后的 .mo 翻译文件
            ├── en/koreader.mo
            └── zh_CN/koreader.mo
```
（仓库根目录另有 `tools/compile_mo.py`，用于把 .po 编译成 .mo）

## 翻译机制

- 源码中的用户可见字符串全部为英文 msgid 并包 `_()`。
- 插件在加载时通过 `localize.setup()` 调用 KOReader 的 `GetText.loadMO()`，将 `l10n/<语言>/koreader.mo` 合并进全局翻译表，无需重新编译 KOReader。
- 语言为 "English"（gettext 的 C locale，本地化被禁用）时直接显示英文 msgid；`en_GB`/`zh_CN` 等语言会加载对应翻译。
- 修改翻译后需重新编译 .mo（无需 msgfmt，仓库内置脚本）：
  `python tools/compile_mo.py locales/zh_CN.po l10n/zh_CN/koreader.mo`


## 使用方法

1. 打开 KOReader
2. 进入菜单 → 工具 → 更多工具 → 256阶灰度抖动
3. 点击 "启用抖动" 开关
4. 打开文档或图片查看效果

## 技术实现

### 核心原理

通过 hook KOReader 的 `_updateWindow` 方法，在每次屏幕刷新前对 blitbuffer 应用 Floyd-Steinberg 抖动算法。

### 算法说明

Floyd-Steinberg 误差扩散算法：
1. 将每个像素的 RGB 值转换为灰度值
2. 量化到 16 阶灰度（步长 = 255/15 ≈ 17）
3. 计算量化误差
4. 将误差按比例扩散到相邻像素：
   - 右：7/16
   - 左下：3/16
   - 下：5/16
   - 右下：1/16

### 兼容性

- 测试设备：Lenovo Smart Paper (ES103TC1 面板)
- KOReader 版本：2026.07.02
- 需要 KOReader 的 framebuffer 支持

## 开发说明

### 文件结构

```
koreader-plugin/
├── dither256.koplugin/    # 插件目录
│   ├── _meta.lua
│   └── main.lua
├── .gitignore
├── README.md              # 本文件
└── ...                    # 其他开发文档
```

### 调试

查看插件日志：

```powershell
adb logcat -d -s Dither256
```

## 许可证

AGPL-3.0（与 KOReader 保持一致）

## 相关资源

- [KOReader GitHub](https://github.com/koreader/koreader)
- [KOReader 插件开发文档](https://koreader.rocks/user_guide/zh_Hans.html#L1-plugins)
