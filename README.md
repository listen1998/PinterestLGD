# PinterestLGD

把 Pinterest 的底部导航栏替换成 iOS 原生液态玻璃（Liquid Glass）底栏的注入插件。

原生 `UITabBar` 提供系统玻璃胶囊、透镜和拖动选择；插件只负责隐藏 Pinterest
原底栏、转发点击、跟随显隐，并把重复点击映射回 Pinterest 原按钮的处理。

当前版本：**1.0.0**（2026-12-23，真机验证通过）

## 功能

- **液态玻璃底栏**：首页 / 搜索 / 我的，图标为手绘 Pinterest P 标志、放大镜、
  人物，未选中黑色（深色模式自动变白）、选中 Pinterest 红 `#E60023`，带文字标签。
- **语言跟随系统**：简中「首页/搜索/我的」、繁中「首頁/搜尋/我的」、
  英文 Home/Search/Profile，及日、韩、西、法、德等常见语言，未知语言回退英文。
- **两种位置效果**：标准（与系统底栏齐平）/ 悬浮（旧版，更高更窄）。
  **长按「我的」**打开设置页切换，选择持久化、即时生效。
- **首页重复点击**：直接触发 Pinterest 原 home 按钮 node 的
  TouchUpInside，回顶、刷新都是原按钮效果。
- **显隐跟随**：详情页、弹层时底栏隐藏，返回时恢复（跟随宿主
  `isPINTabBarHidden` 与 presented 控制器，0.5 秒周期同步兜底）。
- **恢复开关**：三指长按任意位置开关插件，关时完整恢复 Pinterest 原底栏，
  选择持久化，坏版本不会把用户困住。
- **诊断报告**：双指长按弹出报告页（日志、宿主状态、原按钮诊断、底部层级），
  一键复制。日志文件在 App 沙盒内拿不到，所以报告在 App 内呈现。

## 构建

独立 dylib（真机测试用），一个脚本：

```sh
./build.sh          # PGBTabBar.dylib + PGBProbe.dylib
./build.sh tabbar   # 只编插件
./build.sh probe    # 只编层级探针（tools/PGBProbe.m）
```

或 Theos 打包（`Makefile` 编同一个 `PGBTabBar.m`）：

```sh
make package
```

编译后自行签名注入 Pinterest（作者用 lcsign）。插件不依赖私有头文件，
所有宿主交互都是运行时动态调用。

## 仓库结构

```
PGBTabBar.m              插件本体（单文件）
PinterestGlassBar.plist  Theos 注入配置
Makefile                 Theos 打包
build.sh                 独立 dylib 构建脚本
tools/PGBProbe.m         视图层级探针（独立 dylib）
tools/Diagnostic.xm      旧 Theos 探针（不再默认构建）
docs/IMPLEMENTATION.md   实现流程、遇到的问题与解决方法
docs/scan-2026-12-23.txt 真机诊断报告存档（v1.0.0 验证依据）
CHANGELOG.md             版本记录
```

## 兼容性

- 真机验证：iOS 27.3，402×874，Pinterest 当时版本（原底栏为
  首页/搜索/已储存三 tab 的 AsyncDisplayKit 实现）。
- 液态玻璃外观需要 iOS 26+ 的系统 `UITabBar`；插件不做任何手动外观覆盖，
  否则会遮住系统玻璃。
- 找不到原底栏按钮或容器时插件什么都不隐藏（安全优先）。

## 文档

实现流程和全部踩坑记录见 [docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md)，
版本变化见 [CHANGELOG.md](CHANGELOG.md)。
