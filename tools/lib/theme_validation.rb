# frozen_string_literal: true

# Shared theme-package validation used by the snapshot builder and the CI
# validator. Pure Ruby (no semalume-ruby or semalume-rs dependency): validates
# compiled semalume.theme packages against schema/theme.schema.json, verifies
# canonical checksums, media/variant/swatch coverage, resolved role contrast in
# HTML and print media, and consistency of committed snapshot assets.

require "json"
require_relative "canonical_json"

module ThemeValidation
  DEFAULT_THRESHOLD = 4.5
  DEFAULT_FOREGROUND = "#000000"
  DEFAULT_BACKGROUND = "#ffffff"
  ANSI_MODES = %w[16 256 truecolor].freeze
  HEX_COLOR = /\A#[0-9a-f]{6}([0-9a-f]{2})?\z/i
  UPSTREAM_ORIGINS = %w[rouge pygments].freeze

  # Vocabulary roles and their parent chain, loaded from the shared
  # semalume-vocabulary.json.
  class Vocabulary
    attr_reader :version, :roles

    def initialize(raw)
      @raw = raw
      @version = raw["version"]
      @roles = Array(raw["roles"]).map { |role| role["name"] }
      @parents = Array(raw["roles"]).each_with_object({}) do |role, out|
        out[role["name"]] = role["parent"]
      end
    end

    def include?(role)
      @roles.include?(role)
    end

    # Ancestry from root to the role itself, matching the resolver order.
    def chain(role)
      chain = []
      current = role
      seen = {}
      while current && !seen[current]
        seen[current] = true
        chain.unshift(current)
        current = @parents[current]
      end
      chain
    end
  end

  module_function

  def load_vocabulary(path)
    Vocabulary.new(JSON.parse(File.read(path)))
  end

  def load_schema(path)
    JSON.parse(File.read(path))
  end

  def load_allowlist(path)
    return { "policy" => {}, "exceptions" => {} } unless path && File.file?(path)

    data = JSON.parse(File.read(path))
    {
      "policy" => data["policy"].is_a?(Hash) ? data["policy"] : {},
      "exceptions" => data["exceptions"].is_a?(Hash) ? data["exceptions"] : {},
    }
  end

  def threshold_for(contrast_gate, allowlist)
    return contrast_gate unless contrast_gate.nil?

    policy_threshold = allowlist.dig("policy", "threshold")
    policy_threshold.is_a?(Numeric) ? policy_threshold.to_f : DEFAULT_THRESHOLD
  end

  # Minimal JSON Schema validator covering the keywords used by
  # schema/theme.schema.json. Strict by construction: unknown properties are
  # rejected wherever the schema says additionalProperties: false.
  def schema_errors(instance, schema, root = schema, path = "$")
    if schema["$ref"]
      ref = schema["$ref"]
      raise ArgumentError, "unsupported $ref #{ref.inspect}" unless ref.start_with?("#/")

      target = ref.delete_prefix("#/").split("/").reduce(root) { |node, key| node[key] }
      return schema_errors(instance, target, root, path)
    end

    errors = []
    if schema.key?("const") && instance != schema["const"]
      errors << "#{path}: must equal #{schema["const"].inspect}"
    end
    if schema.key?("enum") && !schema["enum"].include?(instance)
      errors << "#{path}: must be one of #{schema["enum"].inspect}"
    end
    if schema.key?("oneOf")
      matches = schema["oneOf"].count { |subschema| schema_errors(instance, subschema, root, path).empty? }
      errors << "#{path}: must match exactly one alternative (matched #{matches})" unless matches == 1
    end

    type = schema["type"]
    unless type.nil? || type_matches?(instance, type)
      errors << "#{path}: must be of type #{type}"
      return errors
    end

    if instance.is_a?(String)
      if schema["minLength"] && instance.length < schema["minLength"]
        errors << "#{path}: must be at least #{schema['minLength']} characters"
      end
      if schema["pattern"] && !Regexp.new(schema["pattern"]).match?(instance)
        errors << "#{path}: does not match #{schema['pattern']}"
      end
    end

    if instance.is_a?(Array)
      if schema["minItems"] && instance.length < schema["minItems"]
        errors << "#{path}: must contain at least #{schema['minItems']} items"
      end
      if schema["uniqueItems"] && instance.uniq.length != instance.length
        errors << "#{path}: items must be unique"
      end
      if schema["items"]
        instance.each_with_index do |item, index|
          errors.concat(schema_errors(item, schema["items"], root, "#{path}[#{index}]"))
        end
      end
    end

    if instance.is_a?(Hash)
      Array(schema["required"]).each do |key|
        errors << "#{path}: missing required field #{key.inspect}" unless instance.key?(key)
      end
      properties = schema["properties"] || {}
      instance.each do |key, value|
        if properties.key?(key)
          errors.concat(schema_errors(value, properties[key], root, "#{path}.#{key}"))
        elsif schema["additionalProperties"] == false
          errors << "#{path}: unexpected field #{key.inspect}"
        elsif schema["additionalProperties"].is_a?(Hash)
          errors.concat(schema_errors(value, schema["additionalProperties"], root, "#{path}.#{key}"))
        end
      end
    end

    errors
  end

  def type_matches?(value, type)
    return Array(type).any? { |item| type_matches?(value, item) } if type.is_a?(Array)

    case type
    when "object" then value.is_a?(Hash)
    when "array" then value.is_a?(Array)
    when "string" then value.is_a?(String)
    when "boolean" then value == true || value == false
    when "integer" then value.is_a?(Integer)
    when "number" then value.is_a?(Numeric)
    when "null" then value.nil?
    else true
    end
  end

  # The theme package `checksum` is the canonical checksum of the envelope
  # without the checksum field; a bare `sha256:` prefix proves nothing.
  def checksum_error(theme)
    declared = theme["checksum"].to_s
    return "checksum missing or malformed" unless declared.match?(/\Asha256:[0-9a-f]{64}\z/)

    recomputed = Semalume::CanonicalJSON.checksum(theme.reject { |key, _value| key == "checksum" })
    recomputed == declared ? nil : "canonical checksum mismatch"
  rescue StandardError => error
    "checksum verification failed: #{error.class}: #{error.message}"
  end

  def concrete_color?(value)
    value.is_a?(String) && HEX_COLOR.match?(value)
  end

  def wcag_luminance(hex)
    rgb = hex.delete_prefix("#")[0, 6].scan(/../).map { |part| part.to_i(16) / 255.0 }
    channels = rgb.map { |channel| channel <= 0.03928 ? channel / 12.92 : ((channel + 0.055) / 1.055)**2.4 }
    0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
  end

  def contrast_ratio(foreground, background)
    l1 = wcag_luminance(foreground)
    l2 = wcag_luminance(background)
    high, low = [l1, l2].max, [l1, l2].min
    (high + 0.05) / (low + 0.05)
  end

  def contrast(foreground, background)
    return nil unless concrete_color?(foreground) && concrete_color?(background)

    contrast_ratio(foreground, background).round(2)
  end

  def resolve_style(theme, vocabulary, role)
    style = (theme.dig("fallback", "style") || {}).dup
    vocabulary.chain(role).each do |name|
      selector = theme["selectors"].find do |item|
        item["role"] == name && Array(item["modifiers"]).empty?
      end
      style = style.merge(selector["style"]) if selector
    end
    style
  end

  def base_foreground(theme)
    color = theme.dig("base", "foreground")
    concrete_color?(color) ? color : DEFAULT_FOREGROUND
  end

  def base_background(theme)
    color = theme.dig("base", "background")
    concrete_color?(color) ? color : DEFAULT_BACKGROUND
  end

  def print_page_foreground(theme)
    color = theme.dig("media", "print", "page_foreground")
    concrete_color?(color) ? color : base_foreground(theme)
  end

  def print_page_background(theme)
    color = theme.dig("media", "print", "page_background")
    concrete_color?(color) ? color : base_background(theme)
  end

  # Page background used by previews: a declared base background, otherwise
  # the browser default (white). A `transparent` fallback background is not a
  # page colour.
  def preview_background(theme)
    color = theme.dig("base", "background")
    return color if concrete_color?(color)

    color = theme.dig("fallback", "style", "background")
    concrete_color?(color) ? color : DEFAULT_BACKGROUND
  end

  def print_media(theme)
    media = theme.dig("media", "print")
    media ? media["inherit"] || "declared" : nil
  end

  def variant_kind(id)
    return "dark" if id.end_with?(".dark") || id.end_with?("-dark")
    return "light" if id.end_with?(".light") || id.end_with?("-light")

    nil
  end

  # Resolved colours and raw contrast ratio for every vocabulary role in the
  # requested medium. Transparent role backgrounds inherit the medium's page
  # background (declared base/page background or white).
  def role_contrasts(theme, vocabulary, medium: :html)
    default_foreground = medium == :print ? print_page_foreground(theme) : base_foreground(theme)
    default_background = medium == :print ? print_page_background(theme) : base_background(theme)
    vocabulary.roles.each_with_object({}) do |role, out|
      style = resolve_style(theme, vocabulary, role)
      foreground = concrete_color?(style["foreground"]) ? style["foreground"] : default_foreground
      background = concrete_color?(style["background"]) ? style["background"] : default_background
      out[role] = {
        "foreground" => foreground,
        "background" => background,
        "ratio" => contrast_ratio(foreground, background),
      }
    end
  end

  def media_errors(theme)
    errors = []
    media = theme["media"] || {}
    class_prefix = media.dig("html", "class_prefix")
    errors << "media.html class_prefix missing" unless class_prefix.is_a?(String) && !class_prefix.empty?

    print = media["print"]
    unless print.is_a?(Hash) && print["inherit"] == "html"
      errors << "media.print missing or not inheriting html (print colors are unvalidated)"
    end

    ansi = media["ansi"]
    if ansi.is_a?(Hash)
      modes = Array(ansi["modes"])
      missing_modes = ANSI_MODES - modes
      errors << "media.ansi modes missing #{missing_modes.join(', ')}" unless missing_modes.empty?
      unless modes.include?(ansi["default_mode"])
        errors << "media.ansi default_mode #{ansi['default_mode'].inspect} is not one of #{modes.inspect}"
      end
    else
      errors << "media.ansi missing"
    end
    errors
  end

  def media_coverage(theme)
    media = theme["media"] || {}
    print = media["print"] || {}
    ansi = media["ansi"] || {}
    {
      "html" => { "class_prefix" => media.dig("html", "class_prefix") },
      "print" => {
        "inherit" => print["inherit"],
        "page_background" => print["page_background"],
        "page_foreground" => print["page_foreground"],
      },
      "ansi" => { "default_mode" => ansi["default_mode"], "modes" => Array(ansi["modes"]) },
      "variant" => variant_kind(theme["id"]),
      "base_background" => base_background(theme),
    }
  end

  def variant_errors(theme, id)
    kind = variant_kind(id)
    return [] unless kind

    background = base_background(theme)
    luminance = wcag_luminance(background)
    if kind == "dark" && luminance >= 0.5
      ["#{kind} variant has light base background #{background} (luminance #{luminance.round(3)})"]
    elsif kind == "light" && luminance < 0.5
      ["#{kind} variant has dark base background #{background} (luminance #{luminance.round(3)})"]
    else
      []
    end
  end

  def used_colors(theme)
    colors = []
    colors << theme.dig("base", "foreground") << theme.dig("base", "background")
    colors << theme.dig("fallback", "style", "foreground") << theme.dig("fallback", "style", "background")
    Array(theme["selectors"]).each do |selector|
      style = selector["style"] || {}
      colors << style["foreground"] << style["background"]
    end
    (theme["named_styles"] || {}).each_value do |style|
      colors << style["foreground"] << style["background"]
    end
    colors.compact.select { |color| concrete_color?(color) }.map(&:downcase).uniq.sort
  end

  def swatch_errors(theme, allowed_missing = [])
    errors = []
    palette = Array(theme["palette"])
    names = palette.map { |entry| entry["name"] }
    duplicates = names.tally.select { |_name, count| count > 1 }.keys.sort
    errors << "palette duplicate swatch name(s): #{duplicates.join(', ')}" unless duplicates.empty?

    if palette.empty?
      upstream = theme.dig("provenance", "upstream")
      if theme["extends"].nil? && !UPSTREAM_ORIGINS.include?(upstream)
        errors << "palette is empty (no swatches declared)"
      end
      return errors
    end

    declared = palette.map { |entry| entry["value"].to_s.downcase }
    exceptions = allowed_missing.map(&:downcase)
    missing = (used_colors(theme) - declared - exceptions).sort
    missing.each { |color| errors << "palette is missing a swatch for used color #{color}" }
    errors
  end

  def asset_relative_paths(id)
    ["css/#{id}.css", "print/#{id}.css", "ansi/#{id}.txt", "preview/#{id}.html"]
  end

  def missing_assets(assets_dir, id)
    return [] unless assets_dir

    asset_relative_paths(id).reject do |relative|
      path = File.join(assets_dir, relative)
      File.file?(path) && !File.empty?(path)
    end
  end

  # Verifies that committed snapshot assets match the theme package: every
  # vocabulary role has a CSS rule with the resolved colours, the preview uses
  # the theme page background, and the print stylesheet is the HTML stylesheet
  # behind the page rule. This catches stale snapshots without needing the
  # renderer in CI.
  def snapshot_errors(theme, id, vocabulary, assets_dir)
    return [] unless assets_dir

    errors = missing_assets(assets_dir, id).map { |relative| "missing snapshot asset: #{relative}" }
    return errors unless errors.empty?

    css_path = File.join(assets_dir, "css", "#{id}.css")
    css = File.read(css_path)
    errors.concat(css_snapshot_errors(theme, id, vocabulary, css))
    errors.concat(preview_snapshot_errors(theme, id, assets_dir))

    print_css = File.read(File.join(assets_dir, "print", "#{id}.css"))
    errors << "print stylesheet does not match the HTML stylesheet" unless print_css == "@page { margin: 1in; }\n#{css}"
    errors
  end

  def css_snapshot_errors(theme, id, vocabulary, css)
    errors = []
    class_prefix = theme.dig("media", "html", "class_prefix") || "sl-"
    rules = {}
    css.scan(/^\.#{Regexp.escape(class_prefix)}([a-z0-9_-]+)\{([^}]*)\}\s*$/) do |name, body|
      rules[name] = body
    end

    vocabulary.roles.each do |role|
      class_name = role.gsub(".", "-")
      body = rules[class_name]
      if body.nil?
        errors << "css snapshot missing rule for role #{role} (.#{class_prefix}#{class_name})"
        next
      end
      errors.concat(css_color_errors(role, resolve_style(theme, vocabulary, role), body))
    end

    root_body = rules["root"]
    fallback = theme.dig("fallback", "style") || {}
    if root_body.nil?
      fallback_has_color = concrete_color?(fallback["foreground"]) || concrete_color?(fallback["background"])
      errors << "css snapshot missing root rule (.#{class_prefix}root)" if fallback_has_color
    else
      errors.concat(css_color_errors("text", fallback, root_body))
    end
    errors
  end

  def css_color_errors(role, style, body)
    errors = []
    declarations = body.split(";").map(&:strip).reject(&:empty?)
    foreground = style["foreground"]
    if concrete_color?(foreground)
      expected = "color:#{foreground.downcase}"
      errors << "css snapshot colour mismatch for role #{role}: expected #{expected}" unless declarations.include?(expected)
    end
    background = style["background"]
    if concrete_color?(background)
      expected = "background-color:#{background.downcase}"
      errors << "css snapshot background mismatch for role #{role}: expected #{expected}" unless declarations.include?(expected)
    elsif background == "transparent"
      declared = declarations.find { |declaration| declaration.start_with?("background-color:") }
      errors << "css snapshot background for role #{role} must be transparent" if declared && declared != "background-color:transparent"
    end
    errors
  end

  def preview_snapshot_errors(theme, id, assets_dir)
    path = File.join(assets_dir, "preview", "#{id}.html")
    return ["missing snapshot asset: preview/#{id}.html"] unless File.file?(path)

    expected = preview_background(theme)
    return [] if File.read(path).include?("background:#{expected}")

    ["preview background does not match theme page background #{expected}"]
  end

  def allowlist_entry(allowlist, id)
    entry = allowlist["exceptions"][id]
    entry.is_a?(Hash) ? entry : {}
  end

  def allowlist_theme_errors(allowlist, theme_ids)
    unknown = allowlist["exceptions"].keys - theme_ids
    unknown.sort.map { |id| "contrast allowlist: unknown theme #{id}" }
  end

  # Validates one compiled theme package. Returns the full error list and the
  # receipt written to dist/validation/<id>.json.
  def validate_theme(theme:, id:, vocabulary:, schema:, allowlist:, contrast_gate: DEFAULT_THRESHOLD, assets_dir: nil)
    threshold = threshold_for(contrast_gate, allowlist)
    errors = []
    schema_problems = schema_errors(theme, schema)
    errors.concat(schema_problems.map { |problem| "schema: #{problem}" })
    checksum_problem = checksum_error(theme)
    errors << checksum_problem if checksum_problem
    errors.concat(media_errors(theme))
    errors.concat(variant_errors(theme, id))

    html_contrasts = role_contrasts(theme, vocabulary, medium: :html)
    print_contrasts = role_contrasts(theme, vocabulary, medium: :print)
    below = {}
    (html_contrasts.keys | print_contrasts.keys).sort.each do |role|
      ratio = [html_contrasts[role]["ratio"], print_contrasts[role]["ratio"]].min
      below[role] = ratio if ratio < threshold
    end

    entry = allowlist_entry(allowlist, id)
    allowed = Array(entry["roles"])
    known_roles = vocabulary.roles
    unknown_roles = allowed.reject { |role| known_roles.include?(role) }
    unknown_roles.sort.each { |role| errors << "contrast allowlist: unknown role #{role} for theme #{id}" }

    unallowlisted = below.keys - allowed
    unallowlisted.each do |role|
      measured = html_contrasts[role]["ratio"] <= print_contrasts[role]["ratio"] ? html_contrasts[role] : print_contrasts[role]
      errors << format("contrast gate: role %s is %.2f:1 with %s on %s (below %.2f:1)",
                       role, below[role], measured["foreground"], measured["background"], threshold)
    end

    stale = (allowed & known_roles) - below.keys
    stale.sort.each { |role| errors << format("stale contrast allowlist entry: role %s meets %.2f:1", role, threshold) }
    errors.concat(swatch_errors(theme, Array(entry["swatch_exceptions"])))
    errors.concat(snapshot_errors(theme, id, vocabulary, assets_dir))

    missing = missing_assets(assets_dir, id)
    receipt = {
      "source_theme_present" => true,
      "schema_valid" => schema_problems.empty?,
      "schema_errors" => schema_problems,
      "checksum_verified" => checksum_problem.nil?,
      "media_coverage" => media_coverage(theme),
      "palette_swatches" => Array(theme["palette"]).size,
      "assets_present" => missing.empty?,
      "missing_assets" => missing,
      "css_snapshot" => "dist/css/#{id}.css",
      "ansi_snapshot" => "dist/ansi/#{id}.txt",
      "html_preview" => "dist/preview/#{id}.html",
      "html_preview_background" => preview_background(theme),
      "print_css" => "dist/print/#{id}.css",
      "print_media" => print_media(theme),
      "errors" => errors,
      "contrast_note" => contrast_note(threshold),
      "contrast_gate" => threshold,
      "contrast_gate_passed" => unallowlisted.empty? && stale.empty? && unknown_roles.empty?,
      "allowlisted_roles" => (allowed & below.keys).sort,
      "unallowlisted_roles" => unallowlisted.sort,
      "stale_allowlist_roles" => stale.sort,
      "minimum_contrast" => html_contrasts.values.map { |value| value["ratio"].round(2) }.min,
      "roles_below_4_5" => html_contrasts.select { |_role, value| value["ratio"] < 4.5 }.keys.sort,
      "print_minimum_contrast" => print_contrasts.values.map { |value| value["ratio"].round(2) }.min,
      "print_roles_below_4_5" => print_contrasts.select { |_role, value| value["ratio"] < 4.5 }.keys.sort,
    }
    { "errors" => errors, "receipt" => receipt }
  end

  def contrast_note(threshold)
    "WCAG 2.1 AA contrast ratios of every vocabulary role, resolved with effective foreground/background " \
      "(transparent backgrounds fall back to the theme base, then #ffffff) in HTML and print media; " \
      "gated at #{threshold}:1 with documented exceptions in validation/contrast-allowlist.json. " \
      "Upstream Rouge/Pygments themes are preserved verbatim and are not WCAG-tuned; this is a contrast " \
      "check, not a full accessibility certification."
  end

  def new_report(vocabulary, contrast_gate:, allowlist:)
    threshold = threshold_for(contrast_gate, allowlist)
    {
      "kind" => "semalume.theme-validation",
      "schema_version" => "1.0.0",
      "vocabulary_version" => vocabulary.version,
      "contrast_standard" => "WCAG 2.1 AA",
      "contrast_gate" => threshold,
      "contrast_exceptions" => allowlist["exceptions"].values.sum { |entry| Array(entry["roles"]).size },
      "themes" => {},
    }
  end

  def finalize_report(report)
    themes = report["themes"]
    report["summary"] = {
      "themes" => themes.size,
      "themes_with_errors" => themes.count { |_id, receipt| !receipt["errors"].empty? },
      "themes_with_contrast_exceptions" => themes.count { |_id, receipt| !receipt["allowlisted_roles"].empty? },
      "roles_below_4_5" => themes.values.sum { |receipt| receipt["roles_below_4_5"].size },
      "minimum_contrast" => themes.values.map { |receipt| receipt["minimum_contrast"] }.min,
      "contrast_gate" => report["contrast_gate"],
      "contrast_gate_passed" => themes.values.all? { |receipt| receipt["contrast_gate_passed"] },
      "validation_passed" => themes.values.all? { |receipt| receipt["errors"].empty? },
    }
    report
  end
end
