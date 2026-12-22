# frozen_string_literal: true

require 'csv'
require 'fileutils'
require 'json'
require 'tempfile'

class ImporterController < ApplicationController
  MultipleIssuesForUniqueValue = Class.new(RuntimeError)
  NoIssueForUniqueValue = Class.new(RuntimeError)

  DEFAULT_BATCH_SIZE = 50
  MAX_RESULT_ISSUE_LIST = 500

  before_action :find_project
  before_action :authorize

  ISSUE_ATTRS = %i[id subject assigned_to fixed_version
                   author description category priority tracker status
                   start_date due_date done_ratio estimated_hours
                   parent_issue watchers is_private attachments].freeze

  def index; end

  def match
    if params[:file].blank?
      flash[:error] = I18n.t(:flash_csv_file_is_blank)
      redirect_to action: :index
      return
    end

    # Delete existing iip and extracted media to ensure there can't be two iips for a user
    ImportInProgress.where(user_id: User.current.id).find_each do |old_iip|
      RedmineImporter::PackageExtractor.cleanup_for(old_iip.id)
    end
    ImportInProgress.where(user_id: User.current.id).delete_all

    # Create iip first so we have a unique id for its temporary media directory
    iip = ImportInProgress.new(user_id: User.current.id)
    iip.project_id = @project.id if iip.respond_to?(:project_id=)
    iip.quote_char = params[:wrapper]
    iip.col_sep = params[:splitter]
    iip.encoding = params[:encoding]
    iip.created = Time.new
    iip.save!

    begin
      extracted = RedmineImporter::PackageExtractor.extract(params[:file], iip_id: iip.id)
      iip.encoding = extracted.encoding_override if extracted.encoding_override.present?
      iip.col_sep = extracted.col_sep_override if extracted.col_sep_override.present?
      iip.quote_char = extracted.quote_char_override if extracted.quote_char_override.present?
      iip.csv_data = extracted.csv_data
      iip.save!
      @media_count = extracted.media_count
    rescue RedmineImporter::PackageExtractor::Error => e
      RedmineImporter::PackageExtractor.cleanup_for(iip.id)
      iip.delete
      flash[:error] = e.message
      redirect_to project_importer_path(project_id: @project)
      return
    end

    # Put the timestamp in the params to detect
    # users with two imports in progress
    @import_timestamp = iip.created.strftime('%Y-%m-%d %H:%M:%S')
    @original_filename = params[:file].original_filename

    flash.delete(:error)
    validate_csv_data(utf8_csv_data(iip))
    return if flash[:error].present?

    sample_data(iip)
    return if flash[:error].present?

    set_csv_headers(iip)
    return if flash[:error].present?

    @total_rows = count_csv_rows(iip)

    # fields
    @attrs = []
    ISSUE_ATTRS.each do |attr|
      # @attrs.push([l_has_string?("field_#{attr}".to_sym) ? l("field_#{attr}".to_sym) : attr.to_s.humanize, attr])
      @attrs.push([l_or_humanize(attr, prefix: 'field_'), "standard_field-#{attr}"])
    end
    @project.all_issue_custom_fields.each do |cfield|
      @attrs.push([cfield.name, "custom_field-#{cfield.name}"])
    end
    IssueRelation::TYPES.each_pair do |rtype, rinfo|
      @attrs.push([l_or_humanize(rinfo[:name]), "issue_relation-#{rtype}"])
    end
    @attrs.sort!
  end

  def result
    # used for bookkeeping
    flash.delete(:error)

    init_globals

    # Retrieve saved import data
    iip = ImportInProgress.find_by(user_id: User.current.id)
    if iip.nil?
      flash[:error] = 'No import is currently in progress'
      return
    end
    if iip.respond_to?(:project_id) && iip.project_id.present? && iip.project_id != @project.id
      flash[:error] = 'This import belongs to a different project and cannot be completed here.'
      return
    end
    if iip.created.strftime('%Y-%m-%d %H:%M:%S') != params[:import_timestamp]
      flash[:error] = 'You seem to have started another import ' \
        'since starting this one. ' \
        'This import cannot be completed'
      return
    end

    if params[:batch_result].present?
      render_batch_result(iip)
      return
    end

    fields_map = {}
    (params[:fields_map]&.to_unsafe_h || {}).each { |k, v| fields_map[k.unpack('U*').pack('U*')] = v }

    opts = build_import_options(params, fields_map)
    @attrs_map = fields_map.invert
    @use_anonymous = opts[:use_anonymous]

    # validation!
    validate_import_options(opts)
    return if flash[:error].present?

    total_rows = count_csv_rows(iip)
    batch_size = parse_batch_size(params[:batch_size])

    if batch_size.positive? && total_rows > batch_size && !request.xhr?
      init_batch_state(iip, opts, fields_map, total_rows, batch_size)
      @import_timestamp = params[:import_timestamp]
      @total_rows = total_rows
      @batch_size = batch_size
      @batch_url = url_for(controller: 'importer', action: 'batch', project_id: @project)
      @result_url = url_for(
        controller: 'importer',
        action: 'result',
        project_id: @project,
        import_timestamp: @import_timestamp,
        batch_result: '1'
      )
      render :progress
      return
    end

    run_import_slice(iip, opts, offset: 0, limit: nil)

    unless @failed_issues.empty?
      @failed_issues = @failed_issues.sort
      @headers = @failed_issues[0][1].headers
    end

    finalize_import_cleanup(iip, opts[:use_issue_id])
  end

  def batch
    init_globals

    iip = ImportInProgress.find_by(user_id: User.current.id)
    if iip.nil?
      render json: { error: 'No import is currently in progress' }, status: :unprocessable_entity
      return
    end
    if iip.respond_to?(:project_id) && iip.project_id.present? && iip.project_id != @project.id
      render json: { error: 'This import belongs to a different project and cannot be completed here.' },
             status: :unprocessable_entity
      return
    end
    if iip.created.strftime('%Y-%m-%d %H:%M:%S') != params[:import_timestamp]
      render json: { error: 'Import session mismatch or another import was started.' },
             status: :unprocessable_entity
      return
    end

    state = load_batch_state(iip.id)
    unless state
      render json: { error: 'Batch import state not found. Please restart the import.' },
             status: :unprocessable_entity
      return
    end

    result_url = url_for(
      controller: 'importer',
      action: 'result',
      project_id: @project,
      import_timestamp: params[:import_timestamp],
      batch_result: '1'
    )

    if state['finished']
      render json: batch_progress_payload(state, result_url)
      return
    end

    fields_map = state['fields_map'] || {}
    @attrs_map = fields_map.invert
    opts = deserialize_import_options(state['options'] || {}, fields_map)
    @use_anonymous = opts[:use_anonymous]

    @handle_count = state['handle_count'].to_i
    @create_count = state['create_count'].to_i
    @update_count = state['update_count'].to_i
    @skip_count = state['skip_count'].to_i
    @failed_count = state['failed_count'].to_i
    @affect_projects_issues = state['affect_projects_issues'] || {}
    @processed_issues = state['processed_issues'] || []
    @processed_issues_truncated = state['processed_issues_truncated'] == true
    @messages = state['messages'] || []
    @issue_by_unique_attr = (state['issue_id_by_unique_attr'] || {}).dup
    @failed_issues = {}

    offset = state['offset'].to_i
    batch_size = [state['batch_size'].to_i, 1].max
    total_rows = state['total_rows'].to_i

    processed = run_import_slice(iip, opts, offset: offset, limit: batch_size)
    new_offset = offset + processed

    state['offset'] = [new_offset, total_rows].min
    state['handle_count'] = @handle_count
    state['create_count'] = @create_count
    state['update_count'] = @update_count
    state['skip_count'] = @skip_count
    state['failed_count'] = @failed_count
    state['affect_projects_issues'] = @affect_projects_issues
    state['processed_issues'] = @processed_issues
    state['processed_issues_truncated'] = @processed_issues_truncated
    state['messages'] = @messages

    saved_failed = state['failed_issues'] || []
    @failed_issues.sort.each do |idx, row|
      state['headers'] = row.headers if state['headers'].blank? && row.respond_to?(:headers)
      saved_failed << [idx, row.to_a]
    end
    state['failed_issues'] = saved_failed

    state['issue_id_by_unique_attr'] = @issue_by_unique_attr.each_with_object({}) do |(k, v), h|
      h[k] = v.is_a?(Issue) ? v.id : v
    end

    if new_offset >= total_rows || processed.zero?
      state['finished'] = true
      if opts[:use_issue_id] && ActiveRecord::Base.connection.respond_to?(:reset_pk_sequence!)
        ActiveRecord::Base.connection.reset_pk_sequence!(Issue.table_name)
      end
    end

    save_batch_state(iip.id, state)
    render json: batch_progress_payload(state, result_url)
  rescue StandardError => e
    render json: { error: e.message }, status: :internal_server_error
  end

  def run_import_slice(iip, opts, offset: 0, limit: nil)
    unique_attr_checked = false
    unique_field = opts[:unique_field]
    unique_attr = opts[:unique_attr]
    update_issue = opts[:update_issue]
    update_other_project = opts[:update_other_project]
    send_emails = opts[:send_emails]
    add_categories = opts[:add_categories]
    add_versions = opts[:add_versions]
    use_issue_id = opts[:use_issue_id]
    ignore_non_exist = opts[:ignore_non_exist]
    default_tracker = opts[:default_tracker]
    journal_field = opts[:journal_field]

    csv_opt = { headers: true,
                encoding: 'UTF-8',
                quote_char: iip.quote_char,
                col_sep: iip.col_sep }

    processed_rows = 0
    CSV.new(utf8_csv_data(iip), **csv_opt).each_with_index do |row, idx|
      next if idx < offset
      break if limit && processed_rows >= limit

      processed_rows += 1
      project = Project.find_by(name: fetch('standard_field-project', row))
      project ||= @project

      begin
        row.each do |k, v|
          k = k.unpack('U*').pack('U*') if k.is_a?(String)
          v = v.unpack('U*').pack('U*') if v.is_a?(String)

          row[k] = v
        end

        issue = Issue.new
        issue.notify = false

        issue.id = fetch('standard_field-id', row) if use_issue_id

        tracker = Tracker.find_by(name: fetch('standard_field-tracker', row))
        status = IssueStatus.find_by(name: fetch('standard_field-status', row))
        author = if @attrs_map.key?('standard_field-author') && @attrs_map['standard_field-author']
                   user_for_login!(fetch('standard_field-author', row))
                 else
                   User.current
                 end
        priority = Enumeration.find_by(name: fetch('standard_field-priority', row))
        category_name = fetch('standard_field-category', row)
        category = IssueCategory.find_by(project_id: project.id,
                                         name: category_name)

        if !category \
          && category_name && !category_name.empty? \
          && add_categories

          category = project.issue_categories.build(name: category_name)
          category.save
        end

        if category.blank? && fetch('standard_field-category', row).present?
          @unfound_class = 'Category'
          @unfound_key = fetch('standard_field-category', row)
          raise ActiveRecord::RecordNotFound
        end

        if fetch('standard_field-assigned_to', row).present?
          assigned_to = user_for_login!(fetch('standard_field-assigned_to', row))
          assigned_to = nil if assigned_to == User.anonymous
        else
          assigned_to = nil
        end

        if fetch('standard_field-fixed_version', row).present?
          fixed_version_name = fetch('standard_field-fixed_version', row)
          fixed_version_id = version_id_for_name!(project,
                                                  fixed_version_name,
                                                  add_versions)
        else
          fixed_version_name = nil
          fixed_version_id = nil
        end

        watchers = fetch('standard_field-watchers', row)

        issue.project_id = !project.nil? ? project.id : @project.id
        issue.tracker_id = !tracker.nil? ? tracker.id : default_tracker
        issue.author_id = !author.nil? ? author.id : User.current.id
      rescue ActiveRecord::RecordNotFound
        log_failure(row, "Warning: When adding issue #{@failed_count + 1} below," \
                    " the #{@unfound_class} #{@unfound_key} was not found")
        next
      end

      begin
        unique_attr = translate_unique_attr(issue, unique_field, unique_attr, unique_attr_checked)
        unique_attr_checked = true

        issue, journal = handle_issue_update(issue, row, author, status, update_other_project, journal_field,
                                             unique_attr, unique_field, ignore_non_exist, update_issue)

        project ||= Project.find_by(id: issue.project_id)

        assign_issue_attrs(issue, category, fixed_version_id, assigned_to, status, row, priority, tracker)
        handle_parent_issues(issue, row, ignore_non_exist, unique_attr)
        handle_custom_fields(add_versions, issue, project, row, author, iip)
        handle_attachments(issue, row, author, iip)
        handle_watchers(issue, row, watchers)
      rescue RowFailed
        next
      rescue ActiveRecord::RecordNotFound
        log_failure(row, "Warning: When adding issue #{@failed_count + 1} below," \
                    " the #{@unfound_class} #{@unfound_key} was not found")
        next
      rescue ArgumentError
        log_failure(row, "Warning: When adding issue #{@failed_count + 1} below," \
                    " #{@error_value} is not valid value.")
        next
      end

      issue.singleton_class.include RedmineImporter::Concerns::ValidateStatus

      was_new_record = issue.new_record?

      begin
        issue_saved = issue.save
      rescue ActiveRecord::RecordNotUnique
        issue_saved = false
        @messages << 'This issue id has already been taken.'
      end

      if issue_saved
        @issue_by_unique_attr[row[unique_field]] = issue if unique_field
        target_project = if project && project.id == issue.project_id
                           project
                         else
                           Project.find_by(id: issue.project_id) || @project
                         end
        record_project_issue_result(target_project, issue, was_new_record ? 'created' : 'updated')

        if send_emails
          if update_issue
            if Setting.notified_events.include?('issue_updated') \
               && !(issue.current_journal.details.empty? && issue.current_journal.notes.blank?)

              Mailer.deliver_issue_edit(issue.current_journal)
            end
          else
            if Setting.notified_events.include?('issue_added')
              Mailer.deliver_issue_add(issue)
            end
          end
        end

        # Issue relations
        begin
          IssueRelation::TYPES.each_pair do |rtype, _rinfo|
            next unless row[@attrs_map["issue_relation-#{rtype}"]]

            other_issue = issue_for_unique_attr(unique_attr,
                                                row[@attrs_map["issue_relation-#{rtype}"]],
                                                row)
            relations = issue.relations.select do |r|
              (r.other_issue(issue).id == other_issue.id) \
                && (r.relation_type_for(issue) == rtype)
            end
            next unless relations.empty?

            relation = IssueRelation.new(issue_from: issue,
                                         issue_to: other_issue,
                                         relation_type: rtype)
            relation.save
          end
        rescue NoIssueForUniqueValue
          if ignore_non_exist
            @skip_count += 1
            next
          end
        rescue MultipleIssuesForUniqueValue
          break
        end

        journal

      else
        @failed_count += 1
        @failed_issues[@failed_count] = row
        @messages << 'Warning: The following data-validation errors occurred' \
          " on issue #{@failed_count} in the list below"
        issue.errors.each do |error|
          @messages << "Error: #{error.attribute} #{error.message}"
        end
      end
    end

    processed_rows
  end

  def translate_unique_attr(issue, unique_field, unique_attr, unique_attr_checked)
    # translate unique_attr if it's a custom field -- only on the first issue
    unless unique_attr_checked
      if unique_field && unique_attr.present? && unique_attr != 'standard_field-id'
        if unique_attr.start_with?('custom_field-')
          cf_name = unique_attr.delete_prefix('custom_field-')
          cf = issue.available_custom_fields.detect { |c| c.name == cf_name }
          unique_attr = "cf_#{cf.id}" if cf
        elsif unique_attr.start_with?('standard_field-')
          unique_attr = unique_attr.delete_prefix('standard_field-')
        elsif !ISSUE_ATTRS.include?(unique_attr.to_sym)
          cf = issue.available_custom_fields.detect { |c| c.name == unique_attr }
          unique_attr = "cf_#{cf.id}" if cf
        end
      end
      unique_attr_checked = true
    end
    unique_attr
  end

  def handle_issue_update(issue, row, author, status, update_other_project, journal_field, unique_attr, unique_field, ignore_non_exist, update_issue)
    if update_issue
      begin
        issue = issue_for_unique_attr(unique_attr, row[unique_field], row)

        # ignore other project's issue or not
        if issue.project_id != @project.id && !update_other_project
          @skip_count += 1
          raise RowFailed
        end

        # ignore closed issue except reopen
        if issue.status.is_closed?
          if status.nil? || status.is_closed?
            @skip_count += 1
            raise RowFailed
          end
        end

        # init journal
        note = row[journal_field] || ''
        journal = issue.init_journal(author || User.current,
                                     note || '')
        journal.notify = false # disable journal's notification to use custom one down below
      rescue NoIssueForUniqueValue
        if ignore_non_exist
          @skip_count += 1
          raise RowFailed
        else
          log_failure(row,
                      "Warning: Could not update issue #{@failed_count + 1} below," \
                        " no match for the value #{row[unique_field]} were found")
          raise RowFailed
        end
      rescue MultipleIssuesForUniqueValue
        log_failure(row,
                    "Warning: Could not update issue #{@failed_count + 1} below," \
                      " multiple matches for the value #{row[unique_field]} were found")
        raise RowFailed
      end
    end
    [issue, journal]
  end

  def record_project_issue_result(project, issue, action)
    @handle_count += 1
    if action == 'updated'
      @update_count += 1
    else
      @create_count += 1
    end

    stat = (@affect_projects_issues[project.name] ||= {
      'project_id' => project.id,
      'created' => 0,
      'updated' => 0,
      'total' => 0
    })
    stat[action] = stat[action].to_i + 1
    stat['total'] = stat['total'].to_i + 1

    if @processed_issues.size < MAX_RESULT_ISSUE_LIST
      @processed_issues << {
        'id' => issue.id,
        'subject' => issue.subject.to_s,
        'project_id' => project.id,
        'project_name' => project.name,
        'tracker_name' => issue.tracker&.name.to_s,
        'status_name' => issue.status&.name.to_s,
        'action' => action
      }
    else
      @processed_issues_truncated = true
    end
  end

  def assign_issue_attrs(issue, category, fixed_version_id, assigned_to, status, row, priority, tracker)
    # required attributes
    if assignable?(:status)
      issue.status_id = !status.nil? ? status.id : issue.status_id
    end
    if assignable?(:priority)
      issue.priority_id = !priority.nil? ? priority.id : issue.priority_id
    end
    if assignable?(:subject)
      issue.subject = fetch('standard_field-subject', row) || issue.subject
    end
    if assignable?(:tracker)
      issue.tracker_id = tracker.present? ? tracker.id : issue.tracker_id
    end

    # optional attributes
    issue.description = fetch('standard_field-description', row) if assignable?(:description)
    issue.category_id = category.try(:id) if assignable?(:category)

    %w[start_date due_date].each do |date_field_name|
      next unless assignable?(date_field_name)

      date_field_value = fetch("standard_field-#{date_field_name}", row)

      if date_field_value.present?
        begin
          issue.send("#{date_field_name}=", Date.parse(date_field_value))
        rescue ArgumentError
          @error_value = date_field_value
          raise ArgumentError
        end
      else
        issue.send("#{date_field_name}=", nil)
      end
    end

    if assignable?(:assigned_to)
      issue.assigned_to_id = assigned_to.try(:id)
      unless issue.assigned_to.in?(issue.assignable_users)
        issue.assigned_to = nil
      end
    end
    issue.fixed_version_id = fixed_version_id if assignable?(:fixed_version)
    issue.done_ratio = fetch('standard_field-done_ratio', row) if assignable?(:done_ratio)
    if assignable?(:estimated_hours)
      issue.estimated_hours = fetch('standard_field-estimated_hours', row)
    end
    if assignable?(:is_private)
      issue.is_private = (convert_to_boolean(fetch('standard_field-is_private', row)) || false)
    end
  end

  def assignable?(field)
    raise unless ISSUE_ATTRS.include?(field.to_sym)

    @attrs_map.key?("standard_field-#{field}")
  end

  def handle_parent_issues(issue, row, ignore_non_exist, unique_attr)
    return unless assignable?(:parent_issue)

    parent_value = fetch('standard_field-parent_issue', row)
    issue.parent_issue_id = if parent_value.present?
                              issue_for_unique_attr(unique_attr, parent_value, row).id
                            end
  rescue NoIssueForUniqueValue
    if ignore_non_exist
      @skip_count += 1
    else
      @failed_count += 1
      @failed_issues[@failed_count] = row
      @messages << "Warning: When setting the parent for issue #{@failed_count} below,"\
          " no matches for the value #{parent_value} were found"
      raise RowFailed
    end
  rescue MultipleIssuesForUniqueValue
    @failed_count += 1
    @failed_issues[@failed_count] = row
    @messages << "Warning: When setting the parent for issue #{@failed_count} below," \
        " multiple matches for the value #{parent_value} were found"
    raise RowFailed
  end

  def init_globals
    @handle_count = 0
    @create_count = 0
    @update_count = 0
    @skip_count = 0
    @failed_count = 0
    @failed_issues = {}
    @messages = []
    @affect_projects_issues = {}
    @processed_issues = []
    @processed_issues_truncated = false
    # This is a cache of previously inserted issues indexed by the value
    # the user provided in the unique column
    @issue_by_unique_attr = {}
    # Cache of user id by login
    @user_by_login = {}
    # Cache of Version by name
    @version_id_by_name = {}
    # Cache of CustomFieldEnumeration by name
    @enumeration_id_by_name = {}
  end

  def handle_watchers(issue, row, watchers)
    return unless assignable?(:watchers)

    watcher_failed_count = 0
    if watchers.present?
      project_users = if issue.respond_to?(:addable_watcher_users)
                        issue.addable_watcher_users
                      else
                        issue.project.users.to_a
                      end

      watchers.to_s.split(/[,;\r\n]+/).map(&:strip).reject(&:empty?).each do |watcher|
        begin
          watcher_user = user_for_login!(watcher)
          next if watcher_user.nil? || watcher_user == User.anonymous
          next if issue.watcher_users.include?(watcher_user)

          can_watch = if issue.respond_to?(:addable_watcher_users)
                        project_users.include?(watcher_user)
                      else
                        watcher_user.active? &&
                          project_users.include?(watcher_user) &&
                          (!issue.respond_to?(:visible?) || issue.visible?(watcher_user))
                      end

          issue.add_watcher(watcher_user) if can_watch
        rescue ActiveRecord::RecordNotFound
          if watcher_failed_count == 0
            @failed_count += 1
            @failed_issues[@failed_count] = row
          end
          watcher_failed_count += 1
          @messages << 'Warning: When trying to add watchers on issue' \
                " #{@failed_count} below, User #{watcher} was not found"
        end
      end
    end
    raise RowFailed if watcher_failed_count > 0
  end

  def handle_attachments(issue, row, author, iip)
    return unless assignable?(:attachments)

    raw_files = fetch('standard_field-attachments', row)
    return if raw_files.blank?

    file_names = split_attachment_names(raw_files)
    return if file_names.empty?

    attachment_params = []
    missing_files = []

    file_names.each do |fname|
      media_path = RedmineImporter::PackageExtractor.find_media_file(iip.id, fname)
      if media_path
        attachment = create_uploaded_attachment(media_path, author)
        attachment_params << { 'token' => attachment.token }
      else
        missing_files << fname
      end
    end

    issue.save_attachments(attachment_params) if attachment_params.any?

    return if missing_files.empty?

    @failed_count += 1
    @failed_issues[@failed_count] = row
    @messages << "Warning: When trying to attach files on issue #{@failed_count} below," \
                 " file(s) #{missing_files.join(', ')} were not found in uploaded package"
    raise RowFailed
  end

  def handle_custom_fields(add_versions, issue, project, row, author = User.current, iip = nil)
    custom_failed_count = 0
    cf_values = {}
    issue.reset_custom_values! if issue.respond_to?(:reset_custom_values!)
    available_cfs = issue.available_custom_fields
    if available_cfs.blank? && issue.project_id.present?
      issue.project = Project.find_by(id: issue.project_id) if issue.project.nil?
      issue.tracker = Tracker.find_by(id: issue.tracker_id) if issue.tracker.nil? && issue.tracker_id.present?
      available_cfs = issue.available_custom_fields
    end
    available_cfs.each do |cf|
      next unless @attrs_map.key?("custom_field-#{cf.name}") # this cf is absent or ignored.

      value = row[@attrs_map["custom_field-#{cf.name}"]]
      if cf.multiple
        begin
          cf_values[cf.id.to_s] = process_multivalue_custom_field(project, add_versions, issue, cf, value)
        rescue StandardError => e
          if custom_failed_count == 0
            custom_failed_count += 1
            @failed_count += 1
            @failed_issues[@failed_count] = row
          end
          @messages << "Warning: When trying to set custom field #{cf.name}" \
                         " on issue #{@failed_count} below, value #{value} was invalid (#{e.message})"
        end
      else
        begin
          if value.present?
            value = case cf.field_format
                    when 'user'
                      user = user_id_for_login!(value)
                      if user.in?(cf.format.possible_values_records(cf, issue).map(&:id))
                        user == User.anonymous.id ? nil : user.to_s
                      end
                    when 'version'
                      version_id_for_name!(project, value, add_versions).to_s
                    when 'date'
                      value.to_date.strftime('%Y-%m-%d')
                    when 'bool'
                      convert_to_0_or_1(value)
                    when 'enumeration'
                      enumeration_id_for_name!(cf, value).to_s
                    when 'attachment'
                      fname = split_attachment_names(value).first
                      media_path = iip && RedmineImporter::PackageExtractor.find_media_file(iip.id, fname)
                      unless media_path
                        raise StandardError, "attachment file '#{fname}' not found in uploaded package"
                      end

                      attachment = create_uploaded_attachment(media_path, author)
                      ActiveSupport::HashWithIndifferentAccess.new(token: attachment.token)
                    else
                      value
                    end
          else
            value = nil
          end

          cf_values[cf.id.to_s] = value
        rescue StandardError => e
          if custom_failed_count == 0
            custom_failed_count += 1
            @failed_count += 1
            @failed_issues[@failed_count] = row
          end
          @messages << "Warning: When trying to set custom field #{cf.name}" \
                         " on issue #{@failed_count} below, value #{value} was invalid (#{e.message})"
        end
      end
    end
    issue.custom_field_values = cf_values if cf_values.any?
    raise RowFailed if custom_failed_count > 0
  end

  private

  def fetch(key, row)
    row[@attrs_map[key]]
  end

  def log_failure(row, msg)
    @failed_count += 1
    @failed_issues[@failed_count] = row
    @messages << msg
  end

  def find_project
    @project = Project.find(params[:project_id])
  end

  def flash_message(type, text)
    flash[type] ||= ''
    flash[type] += "#{text}<br/>"
  end

  def validate_csv_data(csv_data)
    if csv_data.lines.to_a.size <= 1
      flash[:error] = 'No data line in your CSV, check the encoding of the file'\
        '<br/><br/>Header :<br/>'.html_safe + csv_data

      redirect_to project_importer_path(project_id: @project)

      nil
    end
  end

  def utf8_csv_data(iip)
    iip.csv_data.to_s.dup.force_encoding(Encoding::UTF_8)
  end

  def sample_data(iip)
    # display sample
    sample_count = 5
    @samples = []
    csv_text = utf8_csv_data(iip)

    begin
      CSV.new(csv_text, headers: true,
                        encoding: 'UTF-8',
                        quote_char: iip.quote_char,
                        col_sep: iip.col_sep).each_with_index do |row, i|
        @samples[i] = row
        break if i >= sample_count
      end # do
    rescue StandardError => e
      csv_data_lines = csv_text.lines.to_a

      error_message = e.message +
                      '<br/><br/>Header :<br/>'.html_safe +
                      csv_data_lines[0].to_s

      # if there was an exception, probably happened on line after the last sampled.
      unless csv_data_lines.empty?
        error_message += '<br/><br/>Error on header or line :<br/>'.html_safe +
                         csv_data_lines[@samples.size + 1].to_s
      end

      flash[:error] = error_message

      redirect_to project_importer_path(project_id: @project)

      nil
    end
  end

  def set_csv_headers(iip)
    @headers = @samples.empty? ? [] : @samples[0].headers

    missing_header_columns = ''
    @headers.each_with_index do |h, i|
      missing_header_columns += " #{i + 1}" if h.nil?
    end

    if missing_header_columns.present?
      flash[:error] = "Column header missing : #{missing_header_columns}" \
      " / #{@headers.size} #{'<br/><br/>Header :<br/>'.html_safe}" \
      " #{utf8_csv_data(iip).lines.to_a[0]}"

      redirect_to project_importer_path(project_id: @project)

      nil
    end
  end

  # Returns the issue object associated with the given value of the given attribute.
  # Raises NoIssueForUniqueValue if not found or MultipleIssuesForUniqueValue
  def issue_for_unique_attr(unique_attr, attr_value, row_data)
    if @issue_by_unique_attr.key?(attr_value)
      cached = @issue_by_unique_attr[attr_value]
      if cached.is_a?(Integer)
        cached = Issue.find_by(id: cached)
        @issue_by_unique_attr[attr_value] = cached if cached
      end
      return cached if cached
    end

    if unique_attr == 'standard_field-id'
      issues = [Issue.find_by(id: attr_value)].compact
    else
      # Use IssueQuery class Redmine >= 2.3.0
      begin
        if Module.const_get('IssueQuery') && IssueQuery.is_a?(Class)
          query_class = IssueQuery
        end
      rescue NameError
        query_class = Query
      end

      query = query_class.new(name: '_importer', project: @project)
      query.add_filter('status_id', '*', [1])
      query.add_filter(unique_attr, '=', [attr_value])

      issues = Issue.joins([:project])
                    .includes(%i[assigned_to status tracker project priority
                                 category fixed_version])
                    .limit(2)
                    .where(query.statement)
    end

    if issues.size > 1
      @failed_count += 1
      @failed_issues[@failed_count] = row_data
      @messages << "Warning: Unique field #{unique_attr} with value " \
        "'#{attr_value}' in issue #{@failed_count} has duplicate record"
      raise MultipleIssuesForUniqueValue, "Unique field #{unique_attr} with" \
        " value '#{attr_value}' has duplicate record"
    elsif issues.empty? || issues[0].nil?
      raise NoIssueForUniqueValue, "No issue with #{unique_attr} of '#{attr_value}' found"
    else
      issues.first
    end
  end

  # Returns the id for the given user or raises RecordNotFound
  # Implements a cache of users based on login name
  def user_for_login!(login)
    begin
      unless @user_by_login.key?(login)
        user = User.find_by_login(login)
        raise ActiveRecord::RecordNotFound, "No user with login #{login}" unless user

        @user_by_login[login] = user
      end
    rescue ActiveRecord::RecordNotFound
      if @use_anonymous || params[:use_anonymous]
        @user_by_login[login] = User.anonymous
      else
        @unfound_class = 'User'
        @unfound_key = login
        raise
      end
    end
    @user_by_login[login]
  end

  def user_id_for_login!(login)
    user = user_for_login!(login)
    user ? user.id : nil
  end

  # Returns the id for the given version or raises RecordNotFound.
  # Implements a cache of version ids based on version name
  # If add_versions is true and a valid name is given,
  # will create a new version and save it when it doesn't exist yet.
  def version_id_for_name!(project, name, add_versions)
    unless @version_id_by_name.key?(name)
      version = project.shared_versions.find_by(name: name)
      unless version
        if name && !name.empty? && add_versions
          version = project.versions.build(name: name)
          version.save
        else
          @unfound_class = 'Version'
          @unfound_key = name
          raise ActiveRecord::RecordNotFound, "No version named #{name}"
        end
      end
      @version_id_by_name[name] = version.id
    end
    @version_id_by_name[name]
  end

  def enumeration_id_for_name!(custom_field, name)
    unless @enumeration_id_by_name.key?(name)
      enumeration = custom_field.enumerations.find_by(name: name).try!(:id)
      if enumeration.nil?
        @unfound_class = 'CustomFieldEnumeration'
        @unfound_key = name
        raise ActiveRecord::RecordNotFound, "No enumeration named #{name}"
      end
      @enumeration_id_by_name[name] = enumeration
    end
    @enumeration_id_by_name[name]
  end

  def process_multivalue_custom_field(project, add_versions, issue, custom_field, csv_val)
    return [] if csv_val.blank?

    csv_val.split(',').map(&:strip).map do |val|
      if custom_field.field_format == 'version'
        version = version_id_for_name!(project, val, add_versions)
        version.to_s
      elsif custom_field.field_format == 'enumeration'
        enumeration_id_for_name!(custom_field, val).to_s
      elsif custom_field.field_format == 'user'
        user = user_id_for_login!(val)
        if user.in?(custom_field.format.possible_values_records(custom_field, issue).map(&:id))
          user == User.anonymous.id ? nil : user.to_s
        end
      else
        val
      end
    end
  end

  def split_attachment_names(raw_value)
    raw_value.to_s.split(/[\r\n;]+/).map(&:strip).reject(&:empty?)
  end

  def create_uploaded_attachment(media_path, author)
    File.open(media_path, 'rb') do |io|
      attachment = Attachment.new(file: io)
      attachment.author = author || User.current
      attachment.filename = File.basename(media_path)
      attachment.content_type = Redmine::MimeType.of(attachment.filename)
      attachment.save!
      attachment
    end
  end

  def convert_to_boolean(raw_value)
    return_value_by raw_value, true, false
  end

  def convert_to_0_or_1(raw_value)
    return_value_by raw_value, '1', '0'
  end

  def return_value_by(raw_value, value_yes, value_no)
    normalized = raw_value.to_s.strip
    downcased = normalized.downcase
    if normalized == I18n.t('general_text_yes') || %w[yes true 1 是].include?(downcased)
      value_yes
    elsif normalized == I18n.t('general_text_no') || %w[no false 0 否].include?(downcased)
      value_no
    end
  end

  def build_import_options(source_params, fields_map)
    unique_field = source_params[:unique_field].blank? ? nil : source_params[:unique_field]
    {
      update_issue: source_params[:update_issue].present?,
      update_other_project: source_params[:update_other_project].present?,
      send_emails: source_params[:send_emails].present?,
      add_categories: source_params[:add_categories].present?,
      add_versions: source_params[:add_versions].present?,
      use_issue_id: source_params[:use_issue_id].present?,
      ignore_non_exist: source_params[:ignore_non_exist].present?,
      use_anonymous: source_params[:use_anonymous].present?,
      unique_field: unique_field,
      unique_attr: fields_map[unique_field],
      default_tracker: source_params[:default_tracker],
      journal_field: source_params[:journal_field]
    }
  end

  def deserialize_import_options(raw_opts, fields_map)
    unique_field = raw_opts['unique_field'].blank? ? nil : raw_opts['unique_field']
    {
      update_issue: raw_opts['update_issue'] == true,
      update_other_project: raw_opts['update_other_project'] == true,
      send_emails: raw_opts['send_emails'] == true,
      add_categories: raw_opts['add_categories'] == true,
      add_versions: raw_opts['add_versions'] == true,
      use_issue_id: raw_opts['use_issue_id'] == true,
      ignore_non_exist: raw_opts['ignore_non_exist'] == true,
      use_anonymous: raw_opts['use_anonymous'] == true,
      unique_field: unique_field,
      unique_attr: fields_map[unique_field],
      default_tracker: raw_opts['default_tracker'],
      journal_field: raw_opts['journal_field']
    }
  end

  def validate_import_options(opts)
    if opts[:unique_attr].blank?
      if opts[:update_issue]
        flash[:error] = l(:text_rmi_specify_unique_field_for_update)
      elsif @attrs_map['standard_field-parent_issue'].present?
        flash[:error] = l(:text_rmi_specify_unique_field_for_column,
                          column: l(:field_parent_issue))
      elsif IssueRelation::TYPES.each_key.any? { |t| @attrs_map["issue_relation-#{t}"].present? }
        IssueRelation::TYPES.each_key do |t|
          if @attrs_map["issue_relation-#{t}"].present?
            flash[:error] = l(:text_rmi_specify_unique_field_for_column,
                              column: l("label_#{t}".to_sym))
          end
        end
      end
    end

    if opts[:use_issue_id] && @attrs_map['standard_field-id'].blank?
      flash[:error] = 'You must specify a column mapping for id' \
        ' when importing using provided issue ids.'
    end
  end

  def parse_batch_size(raw_value)
    return DEFAULT_BATCH_SIZE if raw_value.nil? || raw_value.to_s.strip.empty?

    val = raw_value.to_i
    val.negative? ? 0 : val
  end

  def count_csv_rows(iip)
    csv_opt = { headers: true,
                encoding: 'UTF-8',
                quote_char: iip.quote_char,
                col_sep: iip.col_sep }
    count = 0
    CSV.new(utf8_csv_data(iip), **csv_opt).each { count += 1 }
    count
  rescue StandardError
    0
  end

  def init_batch_state(iip, opts, fields_map, total_rows, batch_size)
    state = {
      'offset' => 0,
      'total_rows' => total_rows,
      'batch_size' => batch_size,
      'handle_count' => 0,
      'create_count' => 0,
      'update_count' => 0,
      'skip_count' => 0,
      'failed_count' => 0,
      'affect_projects_issues' => {},
      'processed_issues' => [],
      'processed_issues_truncated' => false,
      'messages' => [],
      'failed_issues' => [],
      'headers' => [],
      'issue_id_by_unique_attr' => {},
      'fields_map' => fields_map,
      'options' => opts.transform_keys(&:to_s),
      'finished' => false
    }
    save_batch_state(iip.id, state)
  end

  def save_batch_state(iip_id, state)
    path = RedmineImporter::PackageExtractor.state_file_for(iip_id)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate(state), encoding: Encoding::UTF_8)
  end

  def load_batch_state(iip_id)
    path = RedmineImporter::PackageExtractor.state_file_for(iip_id)
    return nil unless File.exist?(path)

    JSON.parse(File.read(path, encoding: Encoding::UTF_8))
  rescue StandardError
    nil
  end

  def batch_progress_payload(state, result_url)
    {
      done: state['finished'] == true,
      offset: state['offset'].to_i,
      total_rows: state['total_rows'].to_i,
      handle_count: state['handle_count'].to_i,
      failed_count: state['failed_count'].to_i,
      skip_count: state['skip_count'].to_i,
      result_url: result_url
    }
  end

  def render_batch_result(iip)
    state = load_batch_state(iip.id)
    unless state
      flash[:error] = 'Batch import state not found.'
      return
    end

    @handle_count = state['handle_count'].to_i
    @create_count = state['create_count'].to_i
    @update_count = state['update_count'].to_i
    @skip_count = state['skip_count'].to_i
    @failed_count = state['failed_count'].to_i
    @affect_projects_issues = state['affect_projects_issues'] || {}
    @processed_issues = state['processed_issues'] || []
    @processed_issues_truncated = state['processed_issues_truncated'] == true
    @messages = state['messages'] || []
    @failed_issues = (state['failed_issues'] || []).sort_by { |item| item[0].to_i }
    @headers = state['headers'] || []

    use_issue_id = state.dig('options', 'use_issue_id') == true
    finalize_import_cleanup(iip, use_issue_id)
  end

  def finalize_import_cleanup(iip, use_issue_id)
    RedmineImporter::PackageExtractor.cleanup_for(iip.id)
    iip.delete

    ImportInProgress.where('created < ?', Time.new - 3 * 24 * 60 * 60).find_each do |expired|
      RedmineImporter::PackageExtractor.cleanup_for(expired.id)
    end
    ImportInProgress.where('created < ?', Time.new - 3 * 24 * 60 * 60).delete_all
    RedmineImporter::PackageExtractor.cleanup_expired

    if use_issue_id && ActiveRecord::Base.connection.respond_to?(:reset_pk_sequence!)
      ActiveRecord::Base.connection.reset_pk_sequence!(Issue.table_name)
    end
  end

  class RowFailed < RuntimeError
  end
end
