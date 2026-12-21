# frozen_string_literal: true

begin
  require 'nkf'
rescue LoadError
  # nkf is not bundled by default in Ruby 3.4+; fallback to String#encode
end

class ImportInProgress < ActiveRecord::Base
  belongs_to :user
  belongs_to :project, optional: true

  before_save :encode_csv_data

  private

  def encode_csv_data
    return if csv_data.blank?

    if encoding == 'GB18030' || encoding == 'GBK'
      raw = csv_data.dup
      raw.force_encoding(Encoding::GB18030)
      utf8 = raw.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      self.csv_data = utf8.delete_prefix("\uFEFF")
      return
    end

    if defined?(NKF) && %w[EUC S].include?(encoding)
      encode = encoding == 'EUC' ? '-E' : '-S'
      self.csv_data = NKF.nkf("#{encode} -w", csv_data).delete_prefix("\uFEFF")
      return
    end

    raw = csv_data.dup
    source_encoding = case encoding
                      when 'U', 'UTF-8'
                        Encoding::UTF_8
                      when 'EUC'
                        Encoding::EUC_JP
                      when 'S'
                        Encoding::Windows_31J
                      else
                        Encoding::UTF_8
                      end
    raw.force_encoding(source_encoding)
    utf8 = raw.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
    self.csv_data = utf8.delete_prefix("\uFEFF")
  end
end
