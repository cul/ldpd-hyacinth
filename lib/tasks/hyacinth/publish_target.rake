namespace :hyacinth do

  namespace :publish_targets do
    # Legacy publish target pids mapped to their new publish target string keys
    def new_string_keys_by_legacy_pt_pid
      @new_string_keys_by_legacy_pt_pid ||= YAML.safe_load_file(File.expand_path('data/legacy_publish_targets.yml', __dir__))
    end

    # Phase 1 - Assigning publish targets to projects
    # Usage: bundle exec rake hyacinth:publish_targets:assign_projects DRY_RUN=true
    desc 'Assign new publish targets to projects based on their legacy enabled publish targets'
    task assign_projects: :environment do
      # Old digital object publish targets pids mapped to their new active record publish target string keys
      new_string_keys_by_legacy_pid = new_string_keys_by_legacy_pt_pid

      dry_run = ENV['DRY_RUN'] == 'true'
      puts 'Dry run: no changes will be saved.' if dry_run

      # Creates an hash of
      # Project => [legacy_enabled_publish_target_pid1, legacy_enabled_publish_target_pid2...]
      legacy_pids_by_project = Project.all.index_with do |project|
          puts "Project #{project.display_label} has these enabled publish targets #{project.enabled_publish_target_pids}"
         project.enabled_publish_target_pids.compact_blank
      end

      puts "========================"

      legacy_pids_by_project = legacy_pids_by_project.select { |_project, legacy_pids| legacy_pids.present? }

      unmapped_pids = legacy_pids_by_project.values.flatten.uniq - new_string_keys_by_legacy_pid.keys
      abort "No mapping for legacy publish targets: #{unmapped_pids.join(', ')}" if unmapped_pids.present?

      # Creates a hash of
      # Project => [new_publish_target_string_key1, new_publish_target_string_key2...]
      # Legacy publish targets mapped to nil don't add a new publish target
      new_string_keys_by_project = legacy_pids_by_project.transform_values do |legacy_pids|
        new_string_keys_by_legacy_pid.select { |legacy_pid, _string_key| legacy_pids.include?(legacy_pid) }.values.compact.uniq
      end

      # Note: This is just a safety check to ensure all new publish targets have been already created.
      publish_targets_by_string_key = PublishTarget.where(string_key: new_string_keys_by_project.values.flatten).index_by(&:string_key)
      puts "Publish targets by string key: #{publish_targets_by_string_key}"
      missing_string_keys = new_string_keys_by_project.values.flatten.uniq - publish_targets_by_string_key.keys
      abort "Publish targets don't exist: #{missing_string_keys.join(', ')}" if missing_string_keys.present?

      errors = []
      ActiveRecord::Base.transaction do
        new_string_keys_by_project.each do |project, string_keys|
          puts "Current project: #{project.string_key}"
          # Legacy publish targets that are mapped to nil
          unmapped_legacy_pids = legacy_pids_by_project[project].select { |legacy_pid| new_string_keys_by_legacy_pid[legacy_pid].nil? }
          puts "WARNING: #{project.string_key}: no new publish target for #{unmapped_legacy_pids.join(', ')}" if unmapped_legacy_pids.present?

          if string_keys.empty?
            puts "WARNING: #{project.string_key}: no new publish targets to assign"
            next
          end

          # Only add missing publish targets in case this task is run multiple times
          publish_targets = string_keys.map { |string_key| publish_targets_by_string_key[string_key] }
          new_publish_targets = publish_targets - project.publish_targets.to_a
          puts "#{project.string_key}: #{string_keys.join(', ')}#{' (already assigned)' if new_publish_targets.empty?}"

          
          next if dry_run || new_publish_targets.empty?
          
          puts "Project #{project.string_key} will be assigned the following publish targets #{new_publish_targets.inspect}"
  
          begin
            project.publish_targets << new_publish_targets
          rescue StandardError => e
            errors << "#{project.string_key}: #{e.message}"
          end
        end

        raise ActiveRecord::Rollback if errors.present?
      end

      abort "ERRORS: nothing was saved.\n#{errors.join("\n")}" if errors.present?
      puts dry_run ? 'Dry run complete: nothing was saved.' : 'Done.'
    end

    # Phase 3 - Assigning publications to digital objects
    # Usage: bundle exec rake hyacinth:publish_targets:assign_publications TARGET=ac FILE=ac.csv DRY_RUN=true
    # TODO: Verify if this step should be run for AC Staging at all since no project enables it and no digital object
    # has it as the publish target
    desc 'Create publication records for digital objects'
    task assign_publications: :environment do
      # FILE is exported from the publish target's Solr and includes:
      # fedora_pid (Hyacinth pid)
      # created_at (used as the publication's created_at, since the object is already published)
      # project_key_ssim (array of Hyacinth project string keys; AC files don't have it)
      # The file is in the tmp folder.
      # Only writes to the publications table.

      # Specify what target we're creating publications for
      string_keys_by_target = {
        'ac' => 'academic_commons',
        'ac_staging' => 'academic_commons_staging', # Possibly remove
        'dlc' => 'dlc_catalog',
        'dlc_staging' => 'dlc_catalog_staging'
      }
      abort "TARGET must be one of: #{string_keys_by_target.keys.join(', ')}" unless string_keys_by_target.key?(ENV['TARGET'])
      abort 'FILE is required' if ENV['FILE'].blank?

      string_key = string_keys_by_target[ENV['TARGET']]
      publish_target = PublishTarget.find_by(string_key: string_key)
      abort "Publish target doesn't exist: #{string_key}" if publish_target.nil?

      csv_path = File.join(Rails.root, 'tmp', ENV['FILE'])

      dry_run = ENV['DRY_RUN'] == 'true'
      puts 'Dry run: no changes will be saved.' if dry_run
      puts "Publish target: #{string_key}, file: #{csv_path}"

      # AC doesn't have projects in Solr, so its objects use the project below when project_key_ssim is blank
      default_project_keys_by_target = {
        'ac' => 'academic_commons',
        'ac_staging' => 'academic_commons' # Possibly remove
      }
      default_project_key = default_project_keys_by_target[ENV['TARGET']]

      # Projects that have this publish target enabled (phase 1)
      enabled_project_keys = publish_target.projects.pluck(:string_key)

      # Published pid => created_at
      created_at_by_pid = {}
      # Published pid => [project string keys]
      project_keys_by_pid = {}
      CSV.open(csv_path, 'rb', headers: true) do |csv|
        csv.each do |row|
          pid = row['fedora_pid'].to_s.strip
          if pid.empty?
            puts "WARNING: row without fedora_pid: #{row.to_h}"
          elsif created_at_by_pid.key?(pid)
            puts "WARNING: #{pid}: duplicate row"
          else
            created_at_by_pid[pid] = row['created_at']
            project_keys = row['project_key_ssim'].to_s.split('|').map(&:strip)
            project_keys = [default_project_key] if project_keys.empty? && default_project_key
            project_keys_by_pid[pid] = project_keys
          end
        end
      end

      counts = {
        'SKIPPED' => 0,
        'NOT IN HYACINTH' => 0,
        'ALREADY EXISTS' => 0,
        'CREATED' => 0,
        'ERROR' => 0
      }
      # Project => number of objects published to this publish target although it isn't enabled for the project.
      not_enabled_count_by_project = Hash.new(0)

      created_at_by_pid.each do |pid, created_at|
        # Skip legacy publish target records
        if new_string_keys_by_legacy_pt_pid.key?(pid)
          puts "SKIPPED: #{pid}: legacy publish target record"
          counts['SKIPPED'] += 1
          next
        end

        record = DigitalObjectRecord.find_by(pid: pid)
        if record.nil?
          puts "NOT IN HYACINTH: #{pid}: published to #{string_key} but digital object record not found"
          counts['NOT IN HYACINTH'] += 1
          next
        end

        publication = Publication.find_by(digital_object_record: record, publish_target: publish_target)

        # In case we run the script again
        if publication
          puts "ALREADY EXISTS: #{pid}: publication status: #{publication.status}"
          counts['ALREADY EXISTS'] += 1
          next
        end

        # The publication is still created because the object is published, but the object can't be saved
        # until this publish target is enabled for its project
        project_keys = project_keys_by_pid[pid]
        if (project_keys & enabled_project_keys).empty?
          project = project_keys.join(', ').presence || 'no project'
          puts "NOT ENABLED FOR PROJECT: #{pid}: #{string_key} isn't enabled for #{project}"
          not_enabled_count_by_project[project] += 1
        end

        begin
          created_at = Time.zone.parse(created_at.to_s)
          puts "WARNING: #{pid}: no created_at, the current time will be used" if created_at.nil?
          puts "#{pid}: creating publication (created at: #{created_at})"
          Publication.create!(digital_object_record: record, publish_target: publish_target, status: :published, created_at: created_at) unless dry_run
          # In a dry run this number represents records that would be created
          counts['CREATED'] += 1
        rescue StandardError => e
          puts "ERROR: #{pid}: #{e.message}"
          counts['ERROR'] += 1
        end
      end

      puts '========================'
      puts dry_run ? 'Dry run complete: nothing was saved.' : 'Done.'
      puts "Publish target: #{string_key}"
      puts "Published objects in #{ENV['FILE']}: #{created_at_by_pid.size}"
      # A high "NOT IN HYACINTH" number can mean that the file doesn't belong to this environment
      counts.each { |outcome, count| puts "#{outcome}: #{count}" }
      not_enabled_count_by_project.each { |project, count| puts "NOT ENABLED FOR PROJECT: #{project}: #{count} objects" }
    end
  end

end