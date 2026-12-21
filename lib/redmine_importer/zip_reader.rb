# frozen_string_literal: true

require 'zlib'

module RedmineImporter
  # Minimal, zero-dependency ZIP archive reader built on Ruby's standard Zlib.
  # Supports STORED (0) and DEFLATED (8) entries, data descriptors (via Central Directory),
  # ZIP64 extra fields, and UTF-8 / GB18030 filenames.
  class ZipReader
    class Error < StandardError; end

    EOCD_SIGNATURE = "PK\x05\x06".b
    CD_SIGNATURE = "PK\x01\x02".b
    LFH_SIGNATURE = "PK\x03\x04".b

    Entry = Struct.new(:name, :method, :compressed_size, :uncompressed_size, :local_header_offset, keyword_init: true)

    def initialize(binary_data)
      @data = binary_data.b
      @entries = parse_central_directory
    end

    attr_reader :entries

    def find_entry(path)
      normalized = normalize_path(path)
      @entries.find { |e| normalize_path(e.name) == normalized }
    end

    def read(entry_or_path)
      entry = entry_or_path.is_a?(Entry) ? entry_or_path : find_entry(entry_or_path)
      return nil unless entry

      offset = entry.local_header_offset
      raise Error, "Invalid local header offset for #{entry.name}" if offset + 30 > @data.bytesize
      raise Error, "Invalid local file header signature for #{entry.name}" unless @data.byteslice(offset, 4) == LFH_SIGNATURE

      lh_name_len = @data.byteslice(offset + 26, 2).unpack1('v')
      lh_extra_len = @data.byteslice(offset + 28, 2).unpack1('v')
      data_start = offset + 30 + lh_name_len + lh_extra_len
      compressed = @data.byteslice(data_start, entry.compressed_size)
      raise Error, "Unexpected EOF reading #{entry.name}" if compressed.nil? || compressed.bytesize < entry.compressed_size

      case entry.method
      when 0
        compressed
      when 8
        Zlib::Inflate.new(-Zlib::MAX_WBITS).inflate(compressed)
      else
        raise Error, "Unsupported ZIP compression method #{entry.method} for #{entry.name}"
      end
    end

    private

    def parse_central_directory
      eocd_offset = find_eocd_offset
      raise Error, 'Not a valid ZIP archive (EOCD not found)' unless eocd_offset

      entries_count = @data.byteslice(eocd_offset + 10, 2).unpack1('v')
      cd_size = @data.byteslice(eocd_offset + 12, 4).unpack1('V')
      cd_offset = @data.byteslice(eocd_offset + 16, 4).unpack1('V')

      list = []
      pos = cd_offset
      cd_end = [cd_offset + cd_size, @data.bytesize].min

      while pos + 46 <= cd_end
        break unless @data.byteslice(pos, 4) == CD_SIGNATURE

        flags = @data.byteslice(pos + 8, 2).unpack1('v')
        method = @data.byteslice(pos + 10, 2).unpack1('v')
        compressed_size = @data.byteslice(pos + 20, 4).unpack1('V')
        uncompressed_size = @data.byteslice(pos + 24, 4).unpack1('V')
        name_len = @data.byteslice(pos + 28, 2).unpack1('v')
        extra_len = @data.byteslice(pos + 30, 2).unpack1('v')
        comment_len = @data.byteslice(pos + 32, 2).unpack1('v')
        local_header_offset = @data.byteslice(pos + 42, 4).unpack1('V')

        raw_name = @data.byteslice(pos + 46, name_len)
        extra = @data.byteslice(pos + 46 + name_len, extra_len) || ''.b

        if compressed_size == 0xFFFFFFFF || uncompressed_size == 0xFFFFFFFF || local_header_offset == 0xFFFFFFFF
          uncompressed_size, compressed_size, local_header_offset = parse_zip64_extra(
            extra, uncompressed_size, compressed_size, local_header_offset
          )
        end

        name = decode_filename(raw_name, flags)
        unless directory_or_metadata?(name)
          list << Entry.new(
            name: name,
            method: method,
            compressed_size: compressed_size,
            uncompressed_size: uncompressed_size,
            local_header_offset: local_header_offset
          )
        end

        pos += 46 + name_len + extra_len + comment_len
        break if entries_count.positive? && list.size >= entries_count && pos >= cd_end
      end

      list
    end

    def find_eocd_offset
      max_search = [65_557, @data.bytesize].min
      start_pos = @data.bytesize - max_search
      @data.rindex(EOCD_SIGNATURE, @data.bytesize - 22)&.then do |idx|
        idx >= start_pos ? idx : nil
      end
    end

    def parse_zip64_extra(extra, uncompressed_size, compressed_size, local_header_offset)
      idx = 0
      while idx + 4 <= extra.bytesize
        header_id = extra.byteslice(idx, 2).unpack1('v')
        data_size = extra.byteslice(idx + 2, 2).unpack1('v')
        idx += 4
        if header_id == 0x0001
          field_pos = idx
          if uncompressed_size == 0xFFFFFFFF && field_pos + 8 <= idx + data_size
            uncompressed_size = extra.byteslice(field_pos, 8).unpack1('Q<')
            field_pos += 8
          end
          if compressed_size == 0xFFFFFFFF && field_pos + 8 <= idx + data_size
            compressed_size = extra.byteslice(field_pos, 8).unpack1('Q<')
            field_pos += 8
          end
          if local_header_offset == 0xFFFFFFFF && field_pos + 8 <= idx + data_size
            local_header_offset = extra.byteslice(field_pos, 8).unpack1('Q<')
          end
          break
        end
        idx += data_size
      end
      [uncompressed_size, compressed_size, local_header_offset]
    end

    def decode_filename(raw_name, flags)
      utf8_flag = (flags & 0x0800) != 0
      if utf8_flag
        return raw_name.dup.force_encoding(Encoding::UTF_8).scrub
      end

      candidate = raw_name.dup.force_encoding(Encoding::UTF_8)
      return candidate if candidate.valid_encoding?

      raw_name.dup.force_encoding(Encoding::GB18030).encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
    rescue StandardError
      raw_name.dup.force_encoding(Encoding::UTF_8).scrub
    end

    def directory_or_metadata?(name)
      return true if name.end_with?('/')
      return true if name.start_with?('__MACOSX/')

      base = File.basename(name)
      base.start_with?('._') || base == '.DS_Store' || base.casecmp('Thumbs.db').zero?
    end

    def normalize_path(path)
      path.to_s.tr('\\', '/').sub(%r{\A/+}, '')
    end
  end
end
