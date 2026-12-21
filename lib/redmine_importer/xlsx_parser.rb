# frozen_string_literal: true

require 'csv'
require 'date'
require 'fileutils'
require 'nokogiri'

module RedmineImporter
  # Parses .xlsx workbooks (first worksheet) into UTF-8 CSV and extracts embedded images
  # into a target media directory. Supports:
  #   1. Floating drawing images (xl/drawings/drawing*.xml)
  #   2. WPS / Excel DISPIMG cell-embedded images (xl/cellimages.xml)
  #   3. Excel 365 RichData cell images (xl/metadata.xml + xl/richData/*)
  class XlsxParser
    class Error < StandardError; end

    BUILTIN_DATE_FORMAT_IDS = ((14..22).to_a + (45..47).to_a).freeze
    DISPIMG_REGEX = /DISPIMG\s*\(\s*"([^"]+)"/i

    Result = Struct.new(:csv_data, :media_files, keyword_init: true)

    def initialize(binary_data, media_dir:)
      @zip = ZipReader.new(binary_data)
      @media_dir = media_dir
      @media_files = []
      @saved_media_by_zip_path = {}
    end

    def parse
      FileUtils.mkdir_p(@media_dir)

      shared_strings = parse_shared_strings
      date_style_indices = parse_date_style_indices
      sheet_path = find_first_worksheet_path
      raise Error, 'No worksheet found in the Excel file.' unless sheet_path

      sheet_xml = @zip.read(sheet_path)
      raise Error, "Worksheet #{sheet_path} could not be read." unless sheet_xml

      # 1. Floating drawing images indexed by [row_0based, col_0based]
      drawing_images = parse_drawing_images(sheet_path)
      # 2. WPS DISPIMG cell images indexed by image ID string
      dispimg_map = parse_cell_images
      # 3. Excel 365 RichData cell images indexed by 1-based vm attribute
      richdata_map = parse_richdata_images

      doc = parse_xml(sheet_xml)
      rows_hash = {}
      max_row = 0
      max_col = 0

      doc.xpath('//sheetData/row').each_with_index do |row_node, fallback_idx|
        row_1based = (row_node['r'] || (fallback_idx + 1)).to_i
        row_0based = row_1based - 1
        max_row = row_0based if row_0based > max_row

        row_node.xpath('./c').each_with_index do |cell, col_fallback|
          ref = cell['r']
          col_0based = ref ? col_ref_to_index(ref) : col_fallback
          max_col = col_0based if col_0based > max_col

          value = extract_cell_value(cell, shared_strings, date_style_indices, dispimg_map, richdata_map)
          rows_hash[[row_0based, col_0based]] = value unless value.nil?
        end
      end

      # Merge floating drawing images into corresponding cells
      drawing_images.each do |(row_0based, col_0based), filenames|
        max_row = row_0based if row_0based > max_row
        max_col = col_0based if col_0based > max_col

        existing = rows_hash[[row_0based, col_0based]].to_s.strip
        combined = if existing.empty?
                     filenames.join("\n")
                   else
                     ([existing] + filenames).uniq.join("\n")
                   end
        rows_hash[[row_0based, col_0based]] = combined
      end

      raise Error, 'The Excel worksheet is empty.' if rows_hash.empty?

      csv_string = CSV.generate(encoding: 'UTF-8') do |csv|
        (0..max_row).each do |r|
          row_values = (0..max_col).map { |c| rows_hash[[r, c]].to_s }
          next if row_values.all?(&:empty?)

          csv << row_values
        end
      end

      Result.new(csv_data: csv_string, media_files: @media_files.uniq)
    end

    private

    def parse_xml(xml_bytes)
      doc = Nokogiri::XML(xml_bytes.to_s.dup.force_encoding(Encoding::UTF_8))
      doc.remove_namespaces!
      doc
    end

    def parse_rels(file_path)
      rels_path = rels_path_for(file_path)
      rels_xml = @zip.read(rels_path)
      return {} unless rels_xml

      doc = parse_xml(rels_xml)
      rels = {}
      doc.xpath('//Relationship').each do |rel|
        id = rel['Id']
        target = rel['Target']
        type = rel['Type']
        next unless id && target

        rels[id] = {
          target: resolve_zip_path(file_path, target),
          type: type.to_s
        }
      end
      rels
    end

    def rels_path_for(file_path)
      dir = File.dirname(file_path)
      base = File.basename(file_path)
      dir == '.' ? "_rels/#{base}.rels" : "#{dir}/_rels/#{base}.rels"
    end

    def resolve_zip_path(base_file, target)
      cleaned = target.to_s.tr('\\', '/')
      return cleaned.sub(%r{\A/+}, '') if cleaned.start_with?('/')

      base_dir = File.dirname(base_file)
      parts = (base_dir == '.' ? [] : base_dir.split('/')) + cleaned.split('/')
      resolved = []
      parts.each do |part|
        next if part.empty? || part == '.'

        if part == '..'
          resolved.pop
        else
          resolved << part
        end
      end
      resolved.join('/')
    end

    def find_first_worksheet_path
      wb_xml = @zip.read('xl/workbook.xml')
      if wb_xml
        wb_rels = parse_rels('xl/workbook.xml')
        doc = parse_xml(wb_xml)
        first_sheet = doc.xpath('//sheets/sheet').first
        if first_sheet
          rid = first_sheet['id']
          return wb_rels[rid][:target] if rid && wb_rels[rid]
        end
      end

      @zip.entries.map(&:name).find { |n| n.match?(%r{\Axl/worksheets/sheet\d+\.xml\z}i) }
    end

    def parse_shared_strings
      xml = @zip.read('xl/sharedStrings.xml')
      return [] unless xml

      doc = parse_xml(xml)
      doc.xpath('//si').map do |si|
        si.xpath('.//t').map(&:text).join
      end
    end

    def parse_date_style_indices
      xml = @zip.read('xl/styles.xml')
      return {} unless xml

      doc = parse_xml(xml)
      custom_date_fmts = {}
      doc.xpath('//numFmts/numFmt').each do |nf|
        fmt_id = nf['numFmtId'].to_i
        code = nf['formatCode'].to_s
        custom_date_fmts[fmt_id] = date_format_code?(code)
      end

      date_styles = {}
      doc.xpath('//cellXfs/xf').each_with_index do |xf, idx|
        fmt_id = xf['numFmtId'].to_i
        if BUILTIN_DATE_FORMAT_IDS.include?(fmt_id) || custom_date_fmts[fmt_id]
          date_styles[idx] = true
        end
      end
      date_styles
    end

    def date_format_code?(code)
      stripped = code.gsub(/"[^"]*"/, '').gsub(/\[[^\]]*\]/, '').gsub(/\\./, '')
      stripped.match?(/[ymd]/i) && !stripped.match?(/[#0]\.?0*%/)
    end

    def parse_drawing_images(sheet_path)
      sheet_rels = parse_rels(sheet_path)
      drawing_paths = sheet_rels.values
                                .select { |r| r[:type].end_with?('/drawing') }
                                .map { |r| r[:target] }

      images_by_cell = Hash.new { |h, k| h[k] = [] }

      drawing_paths.each do |drawing_path|
        drawing_xml = @zip.read(drawing_path)
        next unless drawing_xml

        drawing_rels = parse_rels(drawing_path)
        doc = parse_xml(drawing_xml)

        doc.xpath('//twoCellAnchor | //oneCellAnchor').each do |anchor|
          from_node = anchor.at_xpath('./from')
          next unless from_node

          col = from_node.at_xpath('./col')&.text&.to_i
          row = from_node.at_xpath('./row')&.text&.to_i
          next if col.nil? || row.nil?

          blip = anchor.at_xpath('.//blip')
          next unless blip

          rid = blip['embed'] || blip['link']
          next unless rid && drawing_rels[rid]

          media_zip_path = drawing_rels[rid][:target]
          saved_name = extract_media_file(media_zip_path)
          images_by_cell[[row, col]] << saved_name if saved_name
        end
      end

      images_by_cell
    end

    def parse_cell_images
      xml = @zip.read('xl/cellimages.xml')
      return {} unless xml

      rels = parse_rels('xl/cellimages.xml')
      doc = parse_xml(xml)
      map = {}

      doc.xpath('//cellImage').each do |ci|
        cnvpr = ci.at_xpath('.//cNvPr')
        blip = ci.at_xpath('.//blip')
        next unless cnvpr && blip

        img_id = cnvpr['name']
        rid = blip['embed'] || blip['link']
        next unless img_id && rid && rels[rid]

        saved_name = extract_media_file(rels[rid][:target])
        map[img_id] = saved_name if saved_name
      end

      map
    end

    def parse_richdata_images
      meta_xml = @zip.read('xl/metadata.xml')
      rv_xml = @zip.read('xl/richData/rdrichvalue.xml')
      rv_rel_xml = @zip.read('xl/richData/richValueRel.xml')
      return {} unless meta_xml && rv_xml && rv_rel_xml

      rv_rels = parse_rels('xl/richData/richValueRel.xml')
      rel_entries = parse_xml(rv_rel_xml).xpath('//rel').map { |n| n['id'] }
      rv_nodes = parse_xml(rv_xml).xpath('//rv')

      # Map vm (1-based index in valueMetadata/bk) -> rv index (0-based)
      meta_doc = parse_xml(meta_xml)
      vm_to_media = {}
      meta_doc.xpath('//valueMetadata/bk').each_with_index do |bk, idx|
        rc = bk.at_xpath('./rc')
        next unless rc

        rv_idx = rc['v'].to_i
        rv_node = rv_nodes[rv_idx]
        next unless rv_node

        rel_idx_node = rv_node.xpath('./v').first
        next unless rel_idx_node

        rel_idx = rel_idx_node.text.to_i
        rid = rel_entries[rel_idx]
        next unless rid && rv_rels[rid]

        saved_name = extract_media_file(rv_rels[rid][:target])
        vm_to_media[(idx + 1).to_s] = saved_name if saved_name
      end

      vm_to_media
    rescue StandardError
      {}
    end

    def extract_media_file(zip_path)
      return @saved_media_by_zip_path[zip_path] if @saved_media_by_zip_path.key?(zip_path)

      bytes = @zip.read(zip_path)
      return nil unless bytes

      base = File.basename(zip_path).gsub(/[^0-9A-Za-z._\-\u4e00-\u9fff ]/, '_')
      base = "image_#{@media_files.size + 1}.bin" if base.empty?

      target_name = unique_media_filename(base)
      File.binwrite(File.join(@media_dir, target_name), bytes)

      @media_files << target_name
      @saved_media_by_zip_path[zip_path] = target_name
      target_name
    end

    def unique_media_filename(base)
      return base unless File.exist?(File.join(@media_dir, base))

      ext = File.extname(base)
      stem = File.basename(base, ext)
      counter = 2
      loop do
        candidate = "#{stem}_#{counter}#{ext}"
        return candidate unless File.exist?(File.join(@media_dir, candidate))

        counter += 1
      end
    end

    def extract_cell_value(cell, shared_strings, date_style_indices, dispimg_map, richdata_map)
      # Check Excel 365 RichData cell image first
      vm = cell['vm']
      return richdata_map[vm] if vm && richdata_map.key?(vm)

      # Check WPS / Excel DISPIMG formula
      formula_text = cell.at_xpath('./f')&.text.to_s
      if (match = formula_text.match(DISPIMG_REGEX))
        img_id = match[1]
        return dispimg_map[img_id] if dispimg_map.key?(img_id)
      end

      cell_type = cell['t']
      raw_val = cell.at_xpath('./v')&.text

      val = case cell_type
            when 's'
              raw_val ? shared_strings[raw_val.to_i].to_s : ''
            when 'inlineStr'
              cell.xpath('./is//t').map(&:text).join
            when 'str'
              raw_val.to_s
            when 'b'
              raw_val == '1' ? 'true' : 'false'
            when 'e'
              ''
            else
              format_numeric_or_date(raw_val, cell['s'], date_style_indices)
            end

      if (match = val.match(DISPIMG_REGEX))
        img_id = match[1]
        return dispimg_map[img_id] if dispimg_map.key?(img_id)
      end

      val
    end

    def format_numeric_or_date(raw_val, style_attr, date_style_indices)
      return '' if raw_val.nil? || raw_val.empty?

      style_idx = style_attr&.to_i
      if style_idx && date_style_indices[style_idx]
        serial = Float(raw_val, exception: false)
        if serial && serial >= 1
          date = Date.new(1899, 12, 30) + serial.to_i
          return date.strftime('%Y-%m-%d')
        end
      end

      # Clean trailing .0 for whole numbers represented as floats
      if raw_val.match?(/\A-?\d+\.0+\z/)
        raw_val.split('.').first
      else
        raw_val
      end
    end

    def col_ref_to_index(ref)
      letters = ref.gsub(/[^A-Za-z]/, '').upcase
      letters.each_char.reduce(0) { |acc, ch| acc * 26 + (ch.ord - 'A'.ord + 1) } - 1
    end
  end
end
