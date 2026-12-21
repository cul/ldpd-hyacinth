module DigitalObject::Validation
  extend ActiveSupport::Concern

  VALID_STATES = ['A', 'I', 'D'] # These are based on Fedora values: Active, Inactive and Deleted
  FEDORA_VALID_PID_REGEX = /^([A-Za-z0-9]|-|\.)+:(([A-Za-z0-9])|-|\.|~|_|(%[0-9A-F]{2}))+$/

  included do
    extend ActiveModel::Naming # Required for use with ActiveModel::Errors
  end

  class_methods do
    # Required for use with ActiveModel::Errors
    def human_attribute_name(attr, _options = {})
      attr
    end

    # Required for use with ActiveModel::Errors
    def lookup_ancestors
      [self]
    end
  end

  # Required for use with ActiveModel::Errors
  def read_attribute_for_validation(attr)
    send(attr)
  end

  # Our other method continue below

  def valid?
    @errors.clear
    validate
  end

  # This method needs access to previous string keys
  def validate
    validate_title
    validate_state
    validate_dc_type
    validate_project_presence

    # Make sure that none of the identifiers conflict with the PID of another existing Fedora object
    @identifiers.each { |identifier| validate_identifier(identifier) }

    # TODO: Check if @publish_target_string_keys != @previous_publish_target_string_keys
    # if they do not match AND the user is saving without publishing, then add an error to @errors
    # In the UI, display this error as a save error and use JS to revert PT selections to their previous values
    # The error msg that we should the user should tell them that their PT checkboxes got reverted to their previous values
    # TODO: Test this scenario with a CSV import
    # When changing PTs, you must save and publish
    # errors: {
    # "publish_target_modification_without_publish": [
    #   "It's not possible to change PTs without performing a publish action. If you'd like to modify PTs, make sure you publish and save."
    # ] 
    # + revert publish targets to the previous state
    #}
    @errors.add(:publish_target_modification_without_publish, "It's not possible to change PTs without performing a publish action. If you'd like to modify PTs, make sure you publish and save.")

    # A user may have tried to add a publish target that is not allowed for this digital object's project.
    # If so, we'll add an error to the @errors object and notify the user.
    allowed_publish_target_string_keys = allowed_publish_targets.map { |pub_target_data| pub_target_data[:string_key] }
    @publish_target_string_keys.each do |active_publish_target_string_key|
      unless allowed_publish_target_string_keys.include?(active_publish_target_string_key)
        publish_target = PublishTarget.find_by(string_key: active_publish_target_string_key)
        if publish_target.nil?
          @errors.add(:publish_target, "Could not find publish target with string key: #{active_publish_target_string_key}")
        else
          @errors.add(:publish_target, "Publish target #{publish_target.display_label} (#{publish_target.string_key}) is not enabled for this project. You'll need to remove it or enable it.")
        end
      end
    end

    run_custom_validations

    @errors.blank?
  end

  def validate_state
    # State must be among VALID_STATES
    unless VALID_STATES.include?(state)
      errors.add(:state, 'Must be one of: ' + VALID_STATES.join(', '))
    end

    # State cannot be set to 'D' if this object has children
    errors.add(
      :destroy,
      'Cannot set Digital Object as deleted because it has children.  Detach or delete all children first, then try deleting again.'
    ) if state == 'D' && ordered_child_digital_object_pids.length > 0
  end

  def validate_dc_type
    # All DigitalObject must have a @fedora_object with a dc_type within its set of VALID_DC_TYPES
    errors.add(:dc_type, "Is: #{dc_type}. Must be one of: #{self.class.valid_dc_types.join(', ')}") unless self.class.valid_dc_types.include?(dc_type)
  end

  def validate_project_presence
    # Exactly one project is required
    if project.present?
      validate_required_fields(get_flattened_dynamic_field_data(true))
    else
      errors.add(:project, 'Must have a project')
    end
  end

  def run_custom_validations
    # This method should be overwritten by subclasses of DigitalObject::Base if they have custom validations
  end

  def validate_title
    # DigitalObjects MUST have a sort title (though a non-sort portion of the title is not required)
    # ...except if this is a new Asset, since a missing title on a new asset means that we will use
    # the attached file name as the title later in the save process.
    valid_title = @dynamic_field_data['title']
    valid_title &&= @dynamic_field_data['title'][0]
    valid_title &&= @dynamic_field_data['title'][0]['title_sort_portion'].present?
    valid_title ||= (self.new_record? && self.is_a?(DigitalObject::Asset))

    @errors.add(:title_sort_portion, 'Every Digital Object must have a Title -> Sort Portion') unless valid_title
  end

  def validate_required_fields(flattened_dynamic_field_data)
    # Validate the presence of required fields.
    # If a field is required, it must appear at least once in the dynamic_field_data

    required_dynamic_fields = enabled_dynamic_fields.select(&:required)
    required_dynamic_field_string_keys_to_dynamic_fields = required_dynamic_fields.map { |enabled_df| [enabled_df.dynamic_field.string_key, enabled_df.dynamic_field] }.to_h

    required_dynamic_field_string_keys_to_dynamic_fields.each do |string_key, dynamic_field|
      @errors.add(string_key + '.0', 'Missing required field: ' + dynamic_field.parent_dynamic_field_group.display_label + ' -> ' + dynamic_field.display_label) unless flattened_dynamic_field_data.key?(string_key)
    end
  end

  def validate_identifier(identifier)
    invalid_identifier = identifier != pid
    invalid_identifier &&= identifier.match(FEDORA_VALID_PID_REGEX)
    invalid_identifier &&= ActiveFedora::Base.exists?(identifier)

    @errors.add(:identifier, "Cannot assign identifier #{identifier} because a Fedora object with this pid already exists.") if invalid_identifier
  end
end
