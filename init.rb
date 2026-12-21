# frozen_string_literal: true

require 'redmine'

Redmine::Plugin.register :redmine_importer do
  name 'Issue Importer'
  author 'Martin Liu / Leo Hourvitz / Stoyan Zhekov / Jérôme Bataille / Agileware Inc. (maintained by hwiwang)'
  description 'Issue import plugin for Redmine (supports CSV, ZIP with attachments, and XLSX with embedded images).'
  version '1.4.0'
  url 'https://github.com/hwiwang/redmine_importer'
  author_url 'https://github.com/hwiwang'
  requires_redmine version_or_higher: '5.0.0'

  project_module :importer do
    permission :import, importer: %i[index match result]
  end
  menu :project_menu,
       :importer,
       { controller: 'importer', action: 'index' },
       caption: :label_import,
       before: :settings,
       param: :project_id
end
