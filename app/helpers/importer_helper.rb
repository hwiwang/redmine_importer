# frozen_string_literal: true

module ImporterHelper
  def matched_attrs(column)
    matched = ''
    col_str = column.to_s
    col_underscored = col_str.tr(' ', '_')
    @attrs.each do |k, v|
      attr_name = v.to_s[/(?<=-).*/]
      if (attr_name && attr_name.casecmp(col_underscored).zero?) ||
         k.to_s.casecmp(col_str).zero?
        matched = v
      end
    end
    matched
  end

  def force_utf8(str)
    return '' if str.nil?

    str.to_s.dup.force_encoding(Encoding::UTF_8).unpack('U*').pack('U*')
  end
end
