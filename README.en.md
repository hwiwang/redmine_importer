# Redmine Issue Importer (v2.0)

English | [中文](./README.md)

> **Forked from**: [agileware-jp/redmine_importer](https://github.com/agileware-jp/redmine_importer)  
> Fully adapted and enhanced for **Redmine 5 / 6 / 7 (Ruby 3.3 / 3.4 + Rails 7.2 / 8.0 + Zeitwerk)**. Builds upon the original CSV importer with **ZIP attachment package import**, **Excel (`.xlsx`) embedded/floating image import**, **attachment custom field & issue file import**, **AJAX batch import with progress bar**, a **streamlined Create/Update mode switcher**, and a **detailed result page with direct issue links**.

---

## Key Features

* **Full Redmine 5 / 6 / 7 Compatibility**
  * Removed deprecated `unloadable` calls and top-level constants for clean Zeitwerk autoloading.
  * Fixed Rails 7+ Strong Parameters, removed `to_s(:db)` usage, updated `ActiveModel::Error` iteration, and replaced removed `addable_watcher_users` in Redmine 7 (`handle_watchers` fallback checks active/visible project members).
  * Added `project_id` cross-project session validation on `ImportInProgress` and `authorize` checks in `ImporterController`.
* **Zero Additional Gem Dependencies**
  * Pure Ruby `Zlib` ZIP reader and `Nokogiri`-based `.xlsx` parser (reusing Redmine's built-in dependency). Mount directly in official Docker images without running `bundle install`.
  * Automatically falls back to Ruby's native `String#encode` when `nkf` is unavailable on Ruby 3.4+.
* **Three Supported Input Formats**
  1. **CSV (`.csv`)**: Supports UTF-8 (with BOM stripping), **GB18030 / GBK**, EUC-JP, and Shift_JIS.
  2. **ZIP Archive (`.zip`)**: Bundle a CSV (or XLSX) together with images, PDFs, or other attachments. Files are matched by name and attached to both **attachment-type custom fields** (using `HashWithIndifferentAccess` for Redmine 7) and **issue attachments (`Files` column)**.
  3. **Excel Workbook (`.xlsx`)**: Reads the first worksheet, Excel date serials, and embedded images from:
     * **WPS / Excel cell-embedded images** (`DISPIMG` / `xl/cellimages.xml`)
     * **Excel 365 RichData cell images** (`xl/metadata.xml` + `xl/richData/*`)
     * **Floating drawing images** (`xl/drawings/drawing*.xml`)
* **AJAX Batch Import with Progress Bar**
  * Select batch size (`20 / 50 (Recommended) / 100 / 200 / No batching`) on the column matching screen.
  * When row count exceeds the batch size, the importer automatically switches to sequential AJAX batches with a live progress bar and success/failure/skip counters to avoid Nginx / Cloudflare 504 timeouts.
  * Preserves unique-key lookup caches across batches so parent issues and issue relations resolve properly.
* **Streamlined Matching UI & Mode Switcher**
  * Responsive CSS grid layout for column mapping. Fixed the double-dropdown overlap bug when `redmine_searchable_selectbox` (Select2) is installed.
  * Clear **Create new issues / Update existing issues** mode switcher at the top of **Import rules**, dynamically toggling contextual hints, required markers, and update-only options.
* **Detailed Import Result Report**
  * Top summary bar showing total processed, created, updated, skipped, and failed counts.
  * **Affected Projects** table breaking down Created / Updated / Total counts per project with links.
  * **Processed Issues** table listing `#` ID links, action badges (`Created` / `Updated`), project links, tracker, status, and subject links (opening in a new tab, capped at the first 500 entries).

---

## Differences from Upstream `agileware-jp/redmine_importer`

| Area | This Repository (v2.0) | Upstream `agileware-jp/redmine_importer` |
|---|---|---|
| Supported Formats | `.csv`, `.zip` (with attachments), `.xlsx` (with images) | `.csv` only |
| Attachment Custom Fields & Issue Files | Supported (images, PDFs, any attachment) | Not supported |
| Excel Embedded / Floating Images | Supported (WPS / Excel 365 / floating) | Not supported |
| Large Import Handling | AJAX batch import with live progress bar | Background batch persistence |
| External Gem Dependencies | Zero new gems (Docker mount-ready) | Requires `nkf` gem |
| UI & Result Reporting | Grid mapping, Select2 fix, Create/Update switcher, per-project & linked issue list | Basic form & summary count |
| Chinese & Encoding Support | Built-in `GB18030 / GBK`, `是/否` booleans, updated `zh.yml` | Focused on Japanese encodings |

---

## Installation

### 1. Clone into Redmine Plugins Directory

```bash
cd /path/to/redmine/plugins
git clone git@github.com:hwiwang/redmine_importer.git redmine_importer
```

> Make sure the folder name is exactly `redmine_importer`.

### 2. Run Database Migrations

```bash
# Standard installation
bundle exec rake redmine:plugins:migrate NAME=redmine_importer RAILS_ENV=production

# Docker example (container name: redmine)
docker exec -it redmine bundle exec rake redmine:plugins:migrate NAME=redmine_importer RAILS_ENV=production
```

### 3. Restart Redmine & Enable Module

```bash
docker restart redmine
```

1. Go to **Administration → Roles and permissions** and grant the **Import** permission to the desired roles.
2. Open the target project's **Settings → Modules** and enable **Importer**.
3. Click **Import** in the project navigation menu.

---

## Usage

### Option 1: ZIP Package (Best for PDFs, Multiple Images, Mixed Files)

1. Prepare `issues.csv` (UTF-8 or GB18030) and all attachment files (in the archive root or subfolders).
2. In your CSV:
   * **Attachment custom field columns** (e.g., `As-found picture`): enter the filename (e.g., `photo_01.png`).
   * **Issue attachments column** (mapped to **Files**): enter filenames separated by semicolons (`;`) or newlines.
3. Zip everything together and upload. The matching screen displays how many attachments were extracted.

### Option 2: Excel (`.xlsx`) with Embedded Images

1. Put your data in the first sheet with column headers in row 1.
2. Insert images directly into target cells (WPS "Embed in cell" or Excel 365 "Place in Cell" recommended; for floating images, keep the top-left corner inside the target cell).
3. Upload the `.xlsx` file (CSV format settings are ignored automatically), verify extracted filenames in the preview table, and submit.

### Option 3: Updating Existing Issues

1. Map `#` (or your unique identifier column) to `ID` (or the corresponding unique field).
2. Switch **Import mode** to **Update existing issues** and select that column under **Unique field**.
3. Mapped empty cells will clear existing values—set unchanged columns to **Ignore** (`Files` appends new attachments without removing existing ones).

### Option 4: Batch Import for Large Datasets

* Select **Batch size** under **Import rules** (default `50` rows/batch; lower to `20` for image-heavy spreadsheets).
* Clicking **Submit** opens the live progress page and automatically redirects to the final result report upon completion.

---

## Credits & License

* Forked from [agileware-jp/redmine_importer](https://github.com/agileware-jp/redmine_importer). Original authors: Martin Liu, Leo Hourvitz, Stoyan Zhekov, Jérôme Bataille, and Agileware Inc.
* Redmine 7 compatibility, ZIP/XLSX attachment & image import, batch import, UI improvements, and detailed result reporting maintained by [hwiwang](https://github.com/hwiwang).
