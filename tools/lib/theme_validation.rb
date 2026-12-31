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
  DEFAULT_AAA_TARGET = 7.0
  DEFAULT_LARGE_TEXT_UI_THRESHOLD = 3.0
  DEFAULT_FOREGROUND = "#000000"
  DEFAULT_BACKGROUND = "#ffffff"
  ANSI_MODES = %w[16 256 truecolor].freeze
  GATED_PROJECTIONS = %w[html print].freeze
  # Nominal 16-colour ANSI palette and xterm 256-colour cube, matching the
  # semalume-rs ANSI projection quantization so receipts measure the colors a
  # terminal actually receives in each mode.
  ANSI16_PALETTE = [
    [0, 0, 0], [128, 0, 0], [0, 128, 0], [128, 128, 0],
    [0, 0, 128], [128, 0, 128], [0, 128, 128], [192, 192, 192],
    [128, 128, 128], [255, 0, 0], [0, 255, 0], [255, 255, 0],
    [0, 0, 255], [255, 0, 255], [0, 255, 255], [255, 255, 255],
  ].freeze
  XTERM_COLOR_LEVELS = [0, 95, 135, 175, 215, 255].freeze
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

  def format_ratio(value)
    number = value.to_f.round(2)
    text = format("%.2f", number).sub(/0+\z/, "")
    text.end_with?(".") ? "#{text}0" : text
  end

  # xterm 256-colour palette: 16 ANSI colours, the 6x6x6 colour cube, then 24
  # greys. Same order and quantization as the semalume-rs ANSI backend.
  def xterm256_palette
    @xterm256_palette ||= begin
      palette = ANSI16_PALETTE.dup
      XTERM_COLOR_LEVELS.each do |red|
        XTERM_COLOR_LEVELS.each do |green|
          XTERM_COLOR_LEVELS.each do |blue|
            palette << [red, green, blue]
          end
        end
      end
      24.times do |index|
        value = 8 + index * 10
        palette << [value, value, value]
      end
      palette.freeze
    end
  end

  def hex_rgb(hex)
    hex.delete_prefix("#")[0, 6].scan(/../).map { |part| part.to_i(16) }
  end

  def nearest_palette_color(rgb, palette)
    best = palette.first
    best_distance = nil
    palette.each do |candidate|
      distance = ((rgb[0] - candidate[0])**2) + ((rgb[1] - candidate[1])**2) + ((rgb[2] - candidate[2])**2)
      next unless best_distance.nil? || distance < best_distance

      best = candidate
      best_distance = distance
    end
    best
  end

  def quantize_color(color, mode)
    rgb = hex_rgb(color)
    quantized =
      case mode
      when "truecolor" then rgb
      when "256" then nearest_palette_color(rgb, xterm256_palette)
      else nearest_palette_color(rgb, ANSI16_PALETTE)
      end
    format("#%02x%02x%02x", quantized[0], quantized[1], quantized[2])
  end

  def ansi_projection_modes(theme)
    modes = Array(theme.dig("media", "ansi", "modes"))
    ANSI_MODES.select { |mode| modes.include?(mode) }
  end

  def projection_ids(theme)
    GATED_PROJECTIONS + ansi_projection_modes(theme).map { |mode| "ansi.#{mode}" }
  end

  def policy_number(allowlist, key, default)
    value = allowlist.dig("policy", key)
    value.is_a?(Numeric) ? value.to_f : default
  end

  def threshold_for(contrast_gate, allowlist)
    return contrast_gate.to_f unless contrast_gate.nil?

    policy_number(allowlist, "threshold", DEFAULT_THRESHOLD)
  end

  def aaa_target_for(aaa_target, allowlist)
    return aaa_target.to_f unless aaa_target.nil?

    policy_number(allowlist, "aaa_threshold", DEFAULT_AAA_TARGET)
  end

  def large_text_ui_threshold_for(large_text_ui_threshold, allowlist)
    return large_text_ui_threshold.to_f unless large_text_ui_threshold.nil?

    policy_number(allowlist, "large_text_ui_threshold", DEFAULT_LARGE_TEXT_UI_THRESHOLD)
  end

  def effective_media_colors(style, defaults)
    foreground = concrete_color?(style["foreground"]) ? style["foreground"] : defaults[0]
    background = concrete_color?(style["background"]) ? style["background"] : defaults[1]
    [foreground, background]
  end

  # Raw foreground/background contrast for every vocabulary role in every
  # media projection: HTML and print resolve declared page colours, ans
  # ANSI modes quantize the HTML colours through the terminal palette the
  # semalume-rs ANSI projection uses (truecolor is identity).
  def role_projections(theme, vocabulary)
    html_defaults = [base_foreground(theme), base_background(theme)]
    print_defaults = [print_page_foreground(theme), print_page_background(theme)]
    modes = ansi_projection_modes(theme)
    vocabulary.roles.each_with_object({}) do |role, out|
      style = resolve_style(theme, vocabulary, role)
      html_foreground, html_background = effective_media_colors(style, html_defaults)
      print_foreground, print_background = effective_media_colors(style, print_defaults)
      projections = {
        "html" => {
          "foreground" => html_foreground,
          "background" => html_background,
          "ratio" => contrast_ratio(html_foreground, html_background),
        },
        "print" => {
          "foreground" => print_foreground,
          "background" => print_background,
          "ratio" => contrast_ratio(print_foreground, print_background),
        },
      }
      modes.each do |mode|
        foreground = quantize_color(html_foreground, mode)
        background = quantize_color(html_background, mode)
        projections["ansi.#{mode}"] = {
          "foreground" => foreground,
          "background" => background,
          "ratio" => contrast_ratio(foreground, background),
        }
      end
      out[role] = projections
    end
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
    key = medium.to_s
    role_projections(theme, vocabulary).transform_values { |projections| projections.fetch(key) }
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
  # the theme page background and embeds the accessibility contrast receipt,
  # and the print stylesheet is the HTML stylesheet behind the page rule. This
  # catches stale snapshots without needing the renderer in CI.
  def snapshot_errors(theme, id, vocabulary, assets_dir, minimum_contrast: nil, gate: nil)
    return [] unless assets_dir

    errors = missing_assets(assets_dir, id).map { |relative| "missing snapshot asset: #{relative}" }
    return errors unless errors.empty?

    css_path = File.join(assets_dir, "css", "#{id}.css")
    css = File.read(css_path)
    errors.concat(css_snapshot_errors(theme, id, vocabulary, css))
    errors.concat(preview_snapshot_errors(theme, id, assets_dir, minimum_contrast: minimum_contrast, gate: gate))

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

  def preview_snapshot_errors(theme, id, assets_dir, minimum_contrast: nil, gate: nil)
    path = File.join(assets_dir, "preview", "#{id}.html")
    return ["missing snapshot asset: preview/#{id}.html"] unless File.file?(path)

    html = File.read(path)
    errors = []
    expected = preview_background(theme)
    unless html.include?("background:#{expected}")
      errors << "preview background does not match theme page background #{expected}"
    end
    unless minimum_contrast.nil? || gate.nil?
      errors << "preview missing accessibility contrast section (id=\"accessibility\")" unless html.include?('id="accessibility"')
      expected_minimum = format_ratio(minimum_contrast)
      unless html.include?("data-minimum-contrast=\"#{expected_minimum}\"")
        errors << "preview contrast minimum must match #{expected_minimum}"
      end
      expected_gate = format_ratio(gate)
      unless html.include?("data-contrast-gate=\"#{expected_gate}\"")
        errors << "preview contrast gate must match #{expected_gate}"
      end
    end
    errors
  end

  def allowlist_entry(allowlist, id)
    entry = allowlist["exceptions"][id]
    entry.is_a?(Hash) ? entry : {}
  end

  def allowlist_theme_errors(allowlist, theme_ids)
    unknown = allowlist["exceptions"].keys - theme_ids
    unknown.sort.map { |id| "contrast allowlist: unknown theme #{id}" }
  end

  # Roles listed under `large_text_roles` / `ui_roles` are documented WCAG
  # large-text / non-text (UI) exceptions gated at the large-text/UI
  # threshold instead of the normal-text threshold. `roles` is a full
  # per-role exception list (existing policy for upstream imports).
  def entry_role_lists(entry)
    {
      "roles" => Array(entry["roles"]).map(&:to_s),
      "large_text_roles" => Array(entry["large_text_roles"]).map(&:to_s),
      "ui_roles" => Array(entry["ui_roles"]).map(&:to_s),
    }
  end

  def accessible_variant?(id)
    id.to_s.split(/[.-]/).include?("accessible")
  end

  def contrast_level(ratio, threshold, aaa_target, tier, large_text_ui_threshold)
    return "AAA" if ratio >= aaa_target
    return "AA" if ratio >= threshold
    return "AA-large-text-ui" if tier && ratio >= large_text_ui_threshold
    return "large-text-ui-below" if tier

    "below-AA"
  end

  # Validates one compiled theme package. Returns the full error list and the
  # receipt written to dist/validation/<id>.json. The receipt records the
  # measured contrast ratio, pass/fail status and WCAG level of every
  # vocabulary role in every media projection (HTML, print, and the ANSI
  # modes the theme declares), plus documented allowlist/tier exceptions and
  # AAA target flags.
  def validate_theme(theme:, id:, vocabulary:, schema:, allowlist:, contrast_gate: nil,
                     aaa_target: nil, large_text_ui_threshold: nil, assets_dir: nil)
    threshold = threshold_for(contrast_gate, allowlist)
    aaa = aaa_target_for(aaa_target, allowlist)
    large_threshold = large_text_ui_threshold_for(large_text_ui_threshold, allowlist)
    errors = []
    schema_problems = schema_errors(theme, schema)
    errors.concat(schema_problems.map { |problem| "schema: #{problem}" })
    checksum_problem = checksum_error(theme)
    errors << checksum_problem if checksum_problem
    errors.concat(media_errors(theme))
    errors.concat(variant_errors(theme, id))

    projections = role_projections(theme, vocabulary)
    entry = allowlist_entry(allowlist, id)
    lists = entry_role_lists(entry)
    known_roles = vocabulary.roles
    all_listed = lists.values.flatten.uniq
    unknown_roles = all_listed.reject { |role| known_roles.include?(role) }
    unknown_roles.sort.each { |role| errors << "contrast allowlist: unknown role #{role} for theme #{id}" }
    if accessible_variant?(id) && !all_listed.empty?
      errors << "accessible variant #{id} must not use contrast allowlist exceptions (#{all_listed.sort.join(', ')})"
    end

    roles_receipt = {}
    allowlisted = []
    tiered = []
    unallowlisted = []
    stale = []
    roles_below_threshold = []
    roles_meeting_aaa = []
    roles_below_aaa = []

    known_roles.each do |role|
      media = projections.fetch(role)
      gated = GATED_PROJECTIONS.filter_map { |projection| [projection, media[projection]] if media[projection] }
      gated_min = gated.map { |_projection, data| data["ratio"] }.min
      gated_min_measured = gated.min_by { |_projection, data| data["ratio"] }[1]
      full_allowed = lists["roles"].include?(role)
      tier = if lists["large_text_roles"].include?(role)
               "large-text"
             elsif lists["ui_roles"].include?(role)
               "ui"
             end
      role_threshold = tier ? large_threshold : threshold

      if full_allowed
        if gated_min >= threshold
          stale << role
        else
          allowlisted << role
        end
      elsif tier
        if gated_min < large_threshold
          errors << format("large-text/UI contrast gate: role %s is %.2f:1 with %s on %s (below %.2f:1 for %s)",
                           role, gated_min, gated_min_measured["foreground"],
                           gated_min_measured["background"], large_threshold, tier)
          unallowlisted << role
        elsif gated_min >= threshold
          stale << role
        else
          allowlisted << role
          tiered << role
        end
      elsif gated_min < threshold
        errors << format("contrast gate: role %s is %.2f:1 with %s on %s (below %.2f:1)",
                         role, gated_min, gated_min_measured["foreground"],
                         gated_min_measured["background"], threshold)
        unallowlisted << role
      end

      roles_below_threshold << role if gated_min < threshold
      roles_meeting_aaa << role if gated_min >= aaa
      roles_below_aaa << role if gated_min < aaa

      media_receipt = projection_ids(theme).each_with_object({}) do |projection, out|
        data = media[projection]
        next unless data

        out[projection] = {
          "foreground" => data["foreground"],
          "background" => data["background"],
          "ratio" => data["ratio"].round(2),
          "passed" => data["ratio"] >= role_threshold,
        }
      end
      html = media["html"]
      roles_receipt[role] = {
        "foreground" => html["foreground"],
        "background" => html["background"],
        "minimum_contrast" => gated_min.round(2),
        "passed" => gated_min >= role_threshold,
        "aa_passed" => gated_min >= threshold,
        "aaa" => gated_min >= aaa,
        "level" => contrast_level(gated_min, threshold, aaa, tier, large_threshold),
        "allowlisted" => !!(full_allowed || (tier && gated_min < threshold)),
        "tier" => tier,
        "media" => media_receipt,
      }
    end

    stale.sort.each { |role| errors << format("stale contrast allowlist entry: role %s meets %.2f:1", role, threshold) }

    projection_summary = projection_ids(theme).each_with_object({}) do |projection, out|
      ratios = known_roles.filter_map { |role| projections[role].dig(projection, "ratio") }
      next if ratios.empty?

      below = known_roles.count { |role| (data = projections[role][projection]) && data["ratio"] < threshold }
      below_aaa = known_roles.count { |role| (data = projections[role][projection]) && data["ratio"] < aaa }
      out[projection] = {
        "gate_applied" => GATED_PROJECTIONS.include?(projection),
        "advisory" => !GATED_PROJECTIONS.include?(projection),
        "minimum_contrast" => ratios.min.round(2),
        "roles_total" => ratios.length,
        "roles_passed" => ratios.length - below,
        "roles_below_threshold" => below,
        "roles_meeting_aaa" => ratios.length - below_aaa,
        "passed" => below.zero?,
      }
    end

    gated_ratios = known_roles.flat_map do |role|
      GATED_PROJECTIONS.filter_map { |projection| projections[role].dig(projection, "ratio") }
    end
    gated_minimum = gated_ratios.min
    html_ratios = known_roles.map { |role| projections[role]["html"]["ratio"] }
    print_ratios = known_roles.map { |role| projections[role]["print"]["ratio"] }
    html_minimum = html_ratios.min
    print_minimum = print_ratios.min
    html_contrasts = known_roles.each_with_object({}) do |role, out|
      out[role] = projections[role]["html"].merge("ratio" => projections[role]["html"]["ratio"].round(2))
    end
    print_contrasts = known_roles.each_with_object({}) do |role, out|
      out[role] = projections[role]["print"].merge("ratio" => projections[role]["print"]["ratio"].round(2))
    end

    errors.concat(swatch_errors(theme, Array(entry["swatch_exceptions"])))
    errors.concat(snapshot_errors(theme, id, vocabulary, assets_dir,
                                  minimum_contrast: html_minimum, gate: threshold))

    missing = missing_assets(assets_dir, id)
    receipt = {
      "source_theme_present" => true,
      "theme_id" => id,
      "variant" => variant_kind(id),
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
      "contrast_note" => contrast_note(threshold, aaa, large_threshold),
      "contrast_standard" => "WCAG 2.1 AA",
      "contrast_gate" => threshold,
      "contrast_aaa_target" => aaa,
      "contrast_large_text_ui_threshold" => large_threshold,
      "contrast_gate_passed" => unallowlisted.empty? && stale.empty? && unknown_roles.empty?,
      "contrast_aaa_passed" => roles_below_aaa.empty?,
      "roles_total" => known_roles.size,
      "roles_passed" => known_roles.size - roles_below_threshold.size,
      "roles_meeting_aaa_count" => roles_meeting_aaa.size,
      "roles_below_threshold_count" => roles_below_threshold.size,
      "roles_below_aaa_count" => roles_below_aaa.size,
      "allowlisted_roles" => allowlisted.sort,
      "tiered_roles" => tiered.sort,
      "unallowlisted_roles" => unallowlisted.sort,
      "stale_allowlist_roles" => stale.sort,
      "minimum_contrast" => html_minimum.round(2),
      "gated_minimum_contrast" => gated_minimum.round(2),
      "roles_below_4_5" => html_contrasts.select { |_role, value| value["ratio"] < 4.5 }.keys.sort,
      "print_minimum_contrast" => print_minimum.round(2),
      "print_roles_below_4_5" => print_contrasts.select { |_role, value| value["ratio"] < 4.5 }.keys.sort,
      "projections" => projection_summary,
      "roles" => roles_receipt,
    }
    { "errors" => errors, "receipt" => receipt }
  end

  def contrast_note(threshold, aaa_target = DEFAULT_AAA_TARGET, large_text_ui_threshold = DEFAULT_LARGE_TEXT_UI_THRESHOLD)
    "WCAG 2.1 contrast ratios of every vocabulary role, resolved with effective foreground/background " \
      "(transparent backgrounds fall back to the theme base, then #ffffff) in HTML and print media, and " \
      "measured against the nominal ANSI palettes in the theme's ANSI modes (ANSI quantization is terminal-" \
      "palette-dependent and advisory). Normal-text contrast is gated at #{threshold}:1; documented " \
      "large-text/UI exceptions are gated at #{large_text_ui_threshold}:1; the #{aaa_target}:1 AAA target is " \
      "flagged per role and theme. Upstream Rouge/Pygments themes are preserved verbatim and are not " \
      "WCAG-tuned; this is a contrast check, not a full accessibility certification."
  end

  # Deterministic JSON for receipts: ordinary fields are pretty-printed and
  # the per-role map is emitted one compact line per role so receipts stay
  # reviewable and compact.
  def receipt_json(receipt)
    lines = ["{"]
    keys = receipt.keys
    keys.each_with_index do |key, index|
      comma = index == keys.length - 1 ? "" : ","
      value = receipt[key]
      if key == "roles" && value.is_a?(Hash)
        lines << "  \"roles\": {"
        role_keys = value.keys.sort
        role_keys.each_with_index do |role, role_index|
          role_comma = role_index == role_keys.length - 1 ? "" : ","
          lines << "    #{JSON.generate(role)}: #{JSON.generate(value[role])}#{role_comma}"
        end
        lines << "  }#{comma}"
      else
        parts = JSON.pretty_generate(value).split("\n")
        lines << "  #{JSON.generate(key)}: #{parts[0]}#{parts.length == 1 ? comma : ''}"
        parts.drop(1).each { |part| lines << "  #{part}" }
        lines[-1] = "#{lines[-1]}#{comma}" if parts.length > 1
      end
    end
    lines << "}"
    "#{lines.join("\n")}\n"
  end

  # Summary entry of a receipt embedded in summary.json: everything except
  # the per-role map (per-theme receipts hold the full role table).
  def receipt_summary(receipt)
    receipt.reject { |key, _value| key == "roles" }
  end

  def escape_html(value)
    value.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub('"', "&quot;")
  end

  # Self-contained contrast section embedded in theme preview pages (the
  # human-readable theme pages under dist/preview/).
  def accessibility_section_html(receipt)
    rows = receipt["roles"].keys.sort.map do |role|
      entry = receipt["roles"][role]
      ratios = projection_ids_from_receipt(receipt).filter_map do |projection|
        data = entry["media"][projection]
        next unless data

        "#{projection}=#{format_ratio(data['ratio'])}"
      end.join("; ")
      status = entry["passed"] ? "pass" : "fail"
      note = entry["allowlisted"] ? " (allowlisted#{entry['tier'] ? " #{entry['tier']}" : ''})" : ""
      "<tr><td>#{escape_html(role)}</td><td>#{escape_html(ratios)}</td>" \
        "<td>#{format_ratio(entry['minimum_contrast'])}</td>" \
        "<td>#{status} (#{escape_html(entry['level'])})#{note}</td></tr>"
    end
    projection_rows = receipt["projections"].map do |projection, summary|
      gate = summary["gate_applied"] ? "gated" : "advisory"
      "<tr><td>#{escape_html(projection)}</td><td>#{gate}</td>" \
        "<td>#{format_ratio(summary['minimum_contrast'])}</td>" \
        "<td>#{summary['roles_passed']}/#{summary['roles_total']}</td>" \
        "<td>#{summary['passed'] ? 'pass' : 'fail'}</td></tr>"
    end
    gate = format_ratio(receipt["contrast_gate"])
    minimum = format_ratio(receipt["minimum_contrast"])
    aaa_target = format_ratio(receipt["contrast_aaa_target"])
    gate_passed = receipt["contrast_gate_passed"] ? "true" : "false"
    aaa_passed = receipt["contrast_aaa_passed"] ? "true" : "false"
    <<~HTML
      <section id="accessibility" class="theme-accessibility" data-contrast-gate="#{gate}" data-minimum-contrast="#{minimum}" data-aaa-target="#{aaa_target}" data-contrast-gate-passed="#{gate_passed}" data-aaa-passed="#{aaa_passed}">
      <h2>Accessibility contrast</h2>
      <p>WCAG 2.1 contrast ratio of every semantic role against its effective background. Gate #{gate}:1 (normal text, HTML and print) #{receipt['contrast_gate_passed'] ? 'passed' : 'failed'}; AAA target #{aaa_target}:1 #{receipt['contrast_aaa_passed'] ? 'met' : 'not met'}; minimum gated contrast #{minimum}:1; allowlisted roles #{Array(receipt['allowlisted_roles']).size}; large-text/UI threshold #{format_ratio(receipt['contrast_large_text_ui_threshold'])}:1. ANSI contrasts are measured against the nominal terminal palettes and are advisory. Machine-readable receipt: <code>validation/#{escape_html(receipt['theme_id'])}.json</code>.</p>
      <table>
      <thead><tr><th>projection</th><th>scope</th><th>minimum</th><th>roles passed</th><th>status</th></tr></thead>
      <tbody>
      #{projection_rows.join("\n")}
      </tbody>
      </table>
      <details><summary>Per-role contrast ratios and pass/fail status (#{receipt['roles'].size} roles)</summary>
      <table>
      <thead><tr><th>role</th><th>ratio by projection</th><th>minimum gated</th><th>status</th></tr></thead>
      <tbody>
      #{rows.join("\n")}
      </tbody>
      </table>
      </details>
      </section>
    HTML
  end

  def projection_ids_from_receipt(receipt)
    receipt["projections"].keys
  end

  def new_report(vocabulary, contrast_gate:, allowlist:, aaa_target: nil, large_text_ui_threshold: nil)
    threshold = threshold_for(contrast_gate, allowlist)
    aaa = aaa_target_for(aaa_target, allowlist)
    large_threshold = large_text_ui_threshold_for(large_text_ui_threshold, allowlist)
    {
      "kind" => "semalume.theme-validation",
      "schema_version" => "1.1.0",
      "vocabulary_version" => vocabulary.version,
      "contrast_standard" => "WCAG 2.1 AA",
      "contrast_gate" => threshold,
      "contrast_aaa_target" => aaa,
      "contrast_large_text_ui_threshold" => large_threshold,
      "contrast_exceptions" => allowlist["exceptions"].values.sum do |entry|
        lists = entry_role_lists(entry)
        lists["roles"].size + lists["large_text_roles"].size + lists["ui_roles"].size
      end,
      "themes" => {},
    }
  end

  def finalize_report(report)
    themes = report["themes"]
    variants = { "light" => 0, "dark" => 0, "neutral" => 0 }
    themes.each_value do |receipt|
      kind = receipt["variant"] || receipt.dig("media_coverage", "variant")
      variants[kind.nil? ? "neutral" : kind] += 1
    end
    projection_minimums = {}
    themes.each_value do |receipt|
      (receipt["projections"] || {}).each do |projection, summary|
        current = projection_minimums[projection]
        value = summary["minimum_contrast"]
        projection_minimums[projection] = value if current.nil? || value < current
      end
    end
    roles_total = themes.values.sum { |receipt| receipt["roles_total"].to_i }
    report["summary"] = {
      "themes" => themes.size,
      "themes_with_errors" => themes.count { |_id, receipt| !receipt["errors"].empty? },
      "themes_with_contrast_exceptions" => themes.count { |_id, receipt| !receipt["allowlisted_roles"].empty? },
      "themes_meeting_aa" => themes.count { |_id, receipt| receipt["contrast_gate_passed"] },
      "themes_meeting_aaa" => themes.count { |_id, receipt| receipt["contrast_aaa_passed"] },
      "variants" => variants,
      "roles_total" => roles_total,
      "roles_passed" => themes.values.sum { |receipt| receipt["roles_passed"].to_i },
      "roles_meeting_aaa" => themes.values.sum { |receipt| receipt["roles_meeting_aaa_count"].to_i },
      "roles_below_4_5" => themes.values.sum { |receipt| Array(receipt["roles_below_4_5"]).size },
      "roles_below_threshold" => themes.values.sum { |receipt| receipt["roles_below_threshold_count"].to_i },
      "minimum_contrast" => themes.values.map { |receipt| receipt["minimum_contrast"] }.min,
      "gated_minimum_contrast" => themes.values.map { |receipt| receipt["gated_minimum_contrast"] || receipt["minimum_contrast"] }.min,
      "projection_minimum_contrast" => projection_minimums,
      "contrast_gate" => report["contrast_gate"],
      "contrast_aaa_target" => report["contrast_aaa_target"],
      "contrast_gate_passed" => themes.values.all? { |receipt| receipt["contrast_gate_passed"] },
      "validation_passed" => themes.values.all? { |receipt| receipt["errors"].empty? },
    }
    report
  end
end
