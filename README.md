# Redmine Issue Importer (v2.0)

[English](./README.en.md) | 中文

> **Forked from / 基于上游二次开发**：[agileware-jp/redmine_importer](https://github.com/agileware-jp/redmine_importer)  
> 面向 **Redmine 5 / 6 / 7（Ruby 3.3 / 3.4 + Rails 7.2 / 8.0 + Zeitwerk）** 全面适配并增强，在原版 CSV 导入基础上新增 **ZIP 附件包导入**、**Excel（`.xlsx`）内嵌/浮动图片导入**、**文件类型自定义字段与问题底部附件写入**、**前端进度条分批（Batch）导入**、**新建/更新模式切换界面** 以及 **带链接的结果明细报告页**。

---

## 核心特性

* **Redmine 5 / 6 / 7 完整适配**
  * 移除已废弃的 `unloadable` 与顶层常量污染，完全兼容 Zeitwerk 自动加载。
  * 修复 Rails 7+ Strong Parameters、`to_s(:db)` 移除、`ActiveModel::Error` 遍历变更及 Redmine 7 `addable_watcher_users` 移除问题（`handle_watchers` 兼容回退并校验成员可见性）。
  * 增加 `ImportInProgress` 的 `project_id` 跨项目校验与控制器 `authorize` 权限拦截。
* **零新增外部 Gem 依赖**
  * 内置纯 Ruby `Zlib` ZIP 解析器与基于 Redmine 原生 `Nokogiri` 的 `.xlsx` 解析器，Docker 官方镜像挂载即用，无需重新执行 `bundle install`。
  * Ruby 3.4+ 环境缺失 `nkf` 时自动回退至 Ruby 原生 `String#encode`。
* **支持三种导入格式**
  1. **CSV（`.csv`）**：原生支持 UTF-8（自动去 BOM）、**GB18030 / GBK**（中文 Excel 导出）、EUC-JP、Shift_JIS。
  2. **ZIP 压缩包（`.zip`）**：打包 CSV（或 XLSX）与图片/PDF/文档等附件，按文件名自动匹配并写入 **文件类型自定义字段**（如现场照片字段，使用 `HashWithIndifferentAccess` 兼容 Redmine 7）与 **问题底部附件（`文件` 列）**。
  3. **Excel 工作簿（`.xlsx`）**：直接读取首个工作表、日期序列号及图片，同时兼容：
     * **WPS / Excel 嵌入单元格图片**（`DISPIMG` / `xl/cellimages.xml`）
     * **Excel 365 RichData 单元格图片**（`xl/metadata.xml` + `xl/richData/*`）
     * **浮动图片**（`xl/drawings/drawing*.xml`）
* **分批导入（Batch Import）与实时进度条**
  * 字段配对页可选择每批导入条数（`20 / 50（推荐）/ 100 / 200 / 不分批`）。
  * 当数据行数超过每批条数时，自动切换为 AJAX 分批请求并显示实时进度条与成功/失败/跳过统计，避免导入大量带图数据时触发 Nginx / Cloudflare 504 网关超时。
  * 跨批次保留唯一键缓存（`unique_field`），父任务及问题关联可跨批次引用。
* **简化的字段配对与导入模式界面**
  * 字段配对区采用自适应网格布局，修复了与 `redmine_searchable_selectbox`（Select2）同时启用时的双层下拉菜单重影问题。
  * **导入规则** 顶部直接提供 **新增问题 / 更新已存在的问题** 模式切换，自动联动说明提示、必填星号及专属选项面板。
* **清晰的导入结果明细页**
  * 顶部汇总栏精确显示成功处理总数、新建数、更新数、跳过数及失败数。
  * **受影响的项目** 表格按项目列出新建 / 更新 / 合计明细（含项目链接）。
  * **已处理问题清单** 表格列出 `#` 编号链接、操作徽标（新建 / 更新）、项目链接、跟踪、状态与主题链接（默认新标签页打开，最多展示前 500 条）。

---

## 与上游 `agileware-jp/redmine_importer` 的主要差异

| 维度 | 本仓库（v2.0） | 上游 `agileware-jp/redmine_importer` |
|---|---|---|
| 支持格式 | `.csv`、`.zip`（含附件）、`.xlsx`（含图片） | 仅 `.csv` |
| 文件类自定义字段 & 问题附件导入 | 支持（图片、PDF 等任意附件） | 不支持 |
| Excel 单元格/浮动图片提取 | 支持（WPS / Excel 365 / 浮动图） | 不支持 |
| 大数据量防超时 | AJAX 分批导入 + 实时进度条（可选每批条数） | 后台分批持久化导入 |
| 外部 Gem 依赖 | 零新增 Gem，Docker 挂载即用 | 依赖 `nkf` Gem |
| 界面与结果报告 | 网格配对、Select2 重影修复、新建/更新模式切换、结果页项目明细与问题链接清单 | 基础表单与汇总计数 |
| 中文与编码支持 | 内置 `GB18030 / GBK`、布尔值支持 `是/否`、完整中文文案 | 偏重日文编码 |

---

## 安装与升级

### 1. 克隆到 Redmine 插件目录

```bash
cd /path/to/redmine/plugins
git clone git@github.com:hwiwang/redmine_importer.git redmine_importer
```

> 请确保插件目录名严格为 `redmine_importer`。

### 2. 执行数据库迁移

```bash
# 物理机 / 常规部署
bundle exec rake redmine:plugins:migrate NAME=redmine_importer RAILS_ENV=production

# Docker 部署示例（容器名 redmine）
docker exec -it redmine bundle exec rake redmine:plugins:migrate NAME=redmine_importer RAILS_ENV=production
```

### 3. 重启 Redmine 并启用模块

```bash
docker restart redmine
```

1. 进入 **管理 → 角色和权限**，为需要的角色勾选 **导入（Import）** 权限。
2. 进入目标项目的 **配置 → 模块**，勾选启用 **Importer**。
3. 点击项目顶部菜单的 **导入** 即可使用。

---

## 使用说明

### 方式一：ZIP 包导入（推荐用于含 PDF/多图/混合附件场景）

1. 准备 `issues.csv`（UTF-8 或 GB18030）以及所有待上传的图片或文档（可平铺在根目录或放在子文件夹中）。
2. 在 CSV 中：
   * **文件类型自定义字段列**（如 `As-found picture`）：填写对应的文件名（如 `photo_01.png`）。
   * **问题底部附件列**（映射至 **文件 / Files**）：填写文件名；多个文件用分号 `;` 或单元格内换行分隔。
3. 将 CSV 与附件一并打包为 `.zip` 上传，在配对页顶部会提示已提取的附件数量，完成字段映射后提交即可。

### 方式二：Excel（`.xlsx`）直接贴图导入

1. 将数据放在第一个 Sheet，第 1 行为列标题。
2. 在对应列中直接插入图片（推荐 WPS「嵌入单元格」或 Excel 365「放置在单元格中」；若使用浮动图片，请确保图片左上角落在目标单元格内）。
3. 上传 `.xlsx` 文件（CSV 编码与分隔符选项会自动忽略），核对预览表格中的图片文件名与行号后提交。

### 方式三：更新已存在的问题

1. 在 **字段配对** 中将 `#`（或自定义唯一标识列）映射到对应字段（如 `ID`）。
2. 在 **导入规则** 顶部切换为 **更新已存在的问题**，在 **唯一标识字段** 中选择 `#`（或对应唯一列）。
3. 已映射的空单元格会清空原问题对应字段，无需修改的列请设为 **忽略**（**文件** 列为追加模式，空值不会删除原附件）。

### 方式四：大数据量分批导入

* 在 **字段配对 → 导入规则** 中选择 **每批导入条数**（默认 `50` 条/批；若包含大量高分辨率图片，可调低至 `20` 条/批）。
* 点击 **提交** 后页面会自动进入分批进度页，逐批处理并在全部完成后自动跳转至最终导入结果报告页。

---

## 致谢与许可

* 本项目 Fork 自 [agileware-jp/redmine_importer](https://github.com/agileware-jp/redmine_importer)，原作者包括 Martin Liu、Leo Hourvitz、Stoyan Zhekov、Jérôme Bataille 及 Agileware Inc.。
* Redmine 7 适配、ZIP/XLSX 附件及图片导入、分批导入机制、界面优化与结果明细页由 [hwiwang](https://github.com/hwiwang) 维护与扩展。
