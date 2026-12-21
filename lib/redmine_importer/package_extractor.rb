# frozen_string_literal: true

require 'fileutils'

module RedmineImporter
  # Extracts CSV data and accompanying media/attachment files from uploaded
  # .csv, .zip (CSV + images/attachments), or .xlsx (Excel with embedded images) files.
  class PackageExtractor
    class Error < StandardError; end

    Result = Struct.new(
      :csv_data,
      :encoding_override,
      :col_sep_override,
      :quote_char_override,
      :media_count,
      :source_type,
      keyword_init: true
    )

    class << self
      def base_tmp_dir
        Rails.root.join('tmp', 'redmine_importer').to_s
      end

      def media_dir_for(iip_id)
        File.join(base_tmp_dir, "iip_#{iip_id.to_i}")
      end

      def state_file_for(iip_id)
        File.join(media_dir_for(iip_id), '.batch_state.json')
      end

      def cleanup_for(iip_id)
        dir = media_dir_for(iip_id)
        FileUtils.rm_rf(dir) if Dir.exist?(dir)
      end

      def cleanup_expired(max_age_seconds = 3 * 24 * 60 * 60)
        return unless Dir.exist?(base_tmp_dir)

        cutoff = Time.now - max_age_seconds
        Dir.glob(File.join(base_tmp_dir, 'iip_*')).each do |dir|
          next unless File.directory?(dir)

          FileUtils.rm_rf(dir) if File.mtime(dir) < cutoff
        end
      rescue StandardError
        nil
      end

      def list_media_files(iip_id)
        dir = media_dir_for(iip_id)
        return [] unless Dir.exist?(dir)

        Dir.glob(File.join(dir, '**', '*'))
           .select { |p| File.file?(p) && !File.basename(p).start_with?('.') }
           .map { |p| p.delete_prefix("#{dir}/") }
           .sort
      end

      def find_media_file(iip_id, requested_name)
        return nil if requested_name.blank?

        dir = media_dir_for(iip_id)
        return nil unless Dir.exist?(dir)

        normalized = requested_name.to_s.strip.tr('\\', '/').sub(%r{\A\./}, '').sub(%r{\A/+}, '')
        return nil if normalized.empty? || normalized.split('/').include?('..')

        all_files = Dir.glob(File.join(dir, '**', '*')).select { |p| File.file?(p) && !File.basename(p).start_with?('.') }
        return nil if all_files.empty?

        # 1. Exact relative path match
        exact = all_files.find { |p| p.delete_prefix("#{dir}/") == normalized }
        return verify_within_dir(dir, exact) if exact

        # 2. Exact basename match
        req_base = File.basename(normalized)
        by_base = all_files.find { |p| File.basename(p) == req_base }
        return verify_within_dir(dir, by_base) if by_base

        # 3. Case-insensitive relative path or basename match
        down_norm = normalized.downcase
        down_base = req_base.downcase
        ci_match = all_files.find do |p|
          rel = p.delete_prefix("#{dir}/").downcase
          rel == down_norm || File.basename(p).downcase == down_base
        end
        verify_within_dir(dir, ci_match) if ci_match
      end

      def extract(uploaded_file, iip_id:)
        filename = uploaded_file.original_filename.to_s
        ext = File.extname(filename).downcase
        raw_bytes = uploaded_file.read
        media_dir = media_dir_for(iip_id)

        cleanup_for(iip_id)

        case ext
        when '.xlsx'
          extract_xlsx(raw_bytes, media_dir)
        when '.zip'
          extract_zip(raw_bytes, media_dir)
        else
          Result.new(
            csv_data: raw_bytes,
            encoding_override: nil,
            col_sep_override: nil,
            quote_char_override: nil,
            media_count: 0,
            source_type: :csv
          )
        end
      end

      private

      def extract_xlsx(raw_bytes, media_dir)
        parsed = XlsxParser.new(raw_bytes, media_dir: media_dir).parse
        Result.new(
          csv_data: parsed.csv_data,
          encoding_override: 'U',
          col_sep_override: ',',
          quote_char_override: '"',
          media_count: parsed.media_files.size,
          source_type: :xlsx
        )
      rescue ZipReader::Error, XlsxParser::Error => e
        raise Error, "Failed to parse Excel (.xlsx) file: #{e.message}"
      end

      def extract_zip(raw_bytes, media_dir)
        zip = ZipReader.new(raw_bytes)
        entries = zip.entries

        csv_entries = entries.select { |e| File.extname(e.name).downcase == '.csv' }
                             .sort_by { |e| [e.name.count('/'), e.name] }
        xlsx_entries = entries.select { |e| File.extname(e.name).downcase == '.xlsx' }
                              .sort_by { |e| [e.name.count('/'), e.name] }

        if csv_entries.empty? && xlsx_entries.empty?
          raise Error, 'No .csv or .xlsx file found inside the uploaded ZIP archive.'
        end

        FileUtils.mkdir_p(media_dir)
        media_count = 0

        if csv_entries.any?
          primary_csv = csv_entries.first
          csv_bytes = zip.read(primary_csv)

          entries.each do |entry|
            next if entry.equal?(primary_csv)

            if write_safe_media_entry(media_dir, entry.name, zip.read(entry))
              media_count += 1
            end
          end

          Result.new(
            csv_data: csv_bytes,
            encoding_override: nil,
            col_sep_override: nil,
            quote_char_override: nil,
            media_count: media_count,
            source_type: :zip
          )
        else
          primary_xlsx = xlsx_entries.first
          xlsx_result = extract_xlsx(zip.read(primary_xlsx), media_dir)
          media_count = xlsx_result.media_count

          entries.each do |entry|
            next if entry.equal?(primary_xlsx)

            if write_safe_media_entry(media_dir, entry.name, zip.read(entry))
              media_count += 1
            end
          end

          xlsx_result.media_count = media_count
          xlsx_result.source_type = :zip
          xlsx_result
        end
      rescue ZipReader::Error => e
        raise Error, "Failed to read ZIP archive: #{e.message}"
      end

      def write_safe_media_entry(media_dir, entry_name, bytes)
        return false if bytes.nil?

        rel_parts = entry_name.to_s.tr('\\', '/').split('/').reject { |p| p.empty? || p == '.' || p == '..' }
        return false if rel_parts.empty?

        target_path = File.expand_path(File.join(media_dir, *rel_parts))
        expanded_base = File.expand_path(media_dir)
        return false unless target_path.start_with?("#{expanded_base}/")

        FileUtils.mkdir_p(File.dirname(target_path))
        File.binwrite(target_path, bytes)
        true
      end

      def verify_within_dir(dir, path)
        expanded_dir = File.expand_path(dir)
        expanded_path = File.expand_path(path)
        expanded_path.start_with?("#{expanded_dir}/") ? expanded_path : nil
      end
    end
  end
end
