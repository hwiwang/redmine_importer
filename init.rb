# frozen_string_literal: true

require 'redmine'

Redmine::Plugin.register :redmine_importer do
  name 'Issue Importer'
  author 'Martin Liu / Leo Hourvitz / Stoyan Zhekov / Jérôme Bataille / Agileware Inc. (maintained by hwiwang)'
  description 'Issue import plugin for Redmine 5/6/7 (supports CSV, ZIP with attachments, XLSX with embedded images, and batch import). Forked from agileware-jp/redmine_importer.'
  version '2.0'
  url ['https://github.com', 'hwiwang', 'redmine_importer'].join('/')
  author_url 'https://github.com/hwiwang'
  requires_redmine version_or_higher: '5.0.0'

  project_module :importer do
    permission :import, importer: %i[index match result batch]
  end
  menu :project_menu,
       :importer,
       { controller: 'importer', action: 'index' },
       caption: :label_import,
       before: :settings,
       param: :project_id
end
