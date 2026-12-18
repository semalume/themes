#!/usr/bin/env ruby
# frozen_string_literal: true

# Extracts effective Pygments style definitions from the pinned Pygments
# package and emits Semalume theme DSL sources (.slt) through the shared
# Pygments-token -> semantic role mapping table. Theme ids are namespaced as
# "pygments.<style>". Repeatable: re-run against a new pinned Pygments version
# and review the diff.

require "json"
require "open3"
require "optparse"
require_relative "lib/canonical_json"

$LOAD_PATH.unshift(File.expand_path("../../semalume-ruby/lib", __dir__))
require "semalume"

module ExtractPygmentsThemes
  ROOT = File.expand_path("..", __dir__)
  DEFAULT_MAPPING = File.join(ROOT, "mapping", "pygments-tokens.tsv")
  ROUGE_MAPPING = File.join(ROOT, "mapping", "rouge-tokens.tsv")
  PREFIX = "pygments"

  PYGEN_DUMP = <<~'PY'
    import json, inspect
    import pygments
    from pygments.styles import get_all_styles, get_style_by_name
    from pygments.token import Token

    def eff(style, token):
        d = style.style_for_token(token)
        return {
            "color": d.get("color"),
            "bgcolor": d.get("bgcolor"),
            "bold": bool(d.get("bold")),
            "italic": bool(d.get("italic")),
            "underline": bool(d.get("underline")),
        }

    out = {"version": pygments.__version__, "styles": []}
    for sid in sorted(get_all_styles()):
        style = get_style_by_name(sid)
        tokens = []
        for key in style.styles:
            record = eff(style, key)
            record["qualname"] = str(key)
            tokens.append(record)
        klass = style if isinstance(style, type) else style.__class__
        src = inspect.getsourcefile(klass) or ""
        marker = "/pygments/"
        idx = src.find(marker)
        source_file = "pygments/" + src[idx + len(marker):] if idx >= 0 else src.split("/")[-1]
        out["styles"].append({
            "id": sid,
            "class_name": klass.__module__ + "." + klass.__name__,
            "source_file": source_file,
            "background_color": style.background_color,
            "text": eff(style, Token.Text),
            "token_root": eff(style, Token),
            "tokens": tokens,
        })
    print(json.dumps(out))
  PY

  module_function

  def normalize_color(value, prefix: true)
    text = value.to_s.strip.downcase
    text = "##{text}" if prefix && !text.start_with?("#")
    unless text.match?(/\A#[0-9a-f]{3}\z|\A#[0-9a-f]{6}\z|\A#[0-9a-f]{8}\z/)
      raise "unsupported color value: #{value.inspect}"
    end

    text = "##{text[1] * 2}#{text[2] * 2}#{text[3] * 2}" if text.length == 4
    text
  end

  def luminance(hex)
    rgb = hex.delete_prefix("#")[0, 6].scan(/../).map { |part| part.to_i(16) / 255.0 }
    channels = rgb.map { |c| c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055)**2.4 }
    0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
  end

  def load_mapping(path)
    mapping = {}
    File.readlines(path, chomp: true).drop(1).each do |line|
      next if line.empty?

      qualname, role, _modifiers, _notes = line.split("\t", -1)
      mapping[qualname] = role if qualname && role
    end
    mapping
  end

  def load_rouge_keys(path)
    keys = {}
    File.readlines(path, chomp: true).drop(1).each do |line|
      next if line.empty?

      keys[line.split("\t", -1).first] = true
    end
    keys
  end

  def style_record(token, base)
    out = {}
    out["foreground"] = token["color"] ? normalize_color(token["color"]) : base["foreground"]
    out["background"] = token["bgcolor"] ? normalize_color(token["bgcolor"]) : base["background"]
    out["bold"] = token["bold"] ? true : false
    out["italic"] = token["italic"] ? true : false
    out["underline"] = token["underline"] ? true : false
    out
  end

  def choose_tokens(tokens, mapping, rouge_keys)
    chosen = {}
    tokens.each do |token|
      qualname = token["qualname"]
      next if qualname == "Token"

      role = mapping[qualname]
      next if role.nil?

      suffix = qualname.start_with?("Token.") ? qualname[6..] : qualname
      priority = [rouge_keys.key?(suffix) ? 1 : 0, qualname.split(".").length, qualname]
      current = chosen[role]
      chosen[role] = [priority, token] if current.nil? || (priority <=> current[0]).positive?
    end
    chosen.transform_values { |(_priority, token)| token }
  end

  def extract_theme(style, mapping, rouge_keys, vocabulary)
    bg = normalize_color(style["background_color"])
    base_style = style["text"] || {}
    base_fg = if base_style["color"]
                normalize_color(base_style["color"])
              else
                luminance(bg) < 0.5 ? "#ffffff" : "#000000"
              end
    base = { "foreground" => base_fg, "background" => bg }

    chosen = choose_tokens(style["tokens"], mapping, rouge_keys)
    selectors = chosen.map do |role, token|
      {
        "role" => role,
        "modifiers" => [],
        "style" => style_record(token, base),
        "source_token" => token["qualname"],
      }
    end.sort_by { |entry| entry["role"] }

    text_selector = selectors.find { |entry| entry["role"] == "text" }
    fallback_style = text_selector ? text_selector["style"] : base.merge(
      "bold" => false, "italic" => false, "underline" => false
    )
    id = "#{PREFIX}.#{style['id']}"

    {
      "kind" => "semalume.theme",
      "schema_version" => "1.0.0",
      "id" => id,
      "name" => id,
      "version" => "1.0.0",
      "vocabulary_version" => vocabulary["version"],
      "variant_of" => nil,
      "palette" => [],
      "base" => base,
      "selectors" => selectors,
      "fallback" => { "role" => "text", "style" => fallback_style },
      "media" => {
        "html" => { "class_prefix" => "sl-" },
        "print" => { "inherit" => "html" },
        "ansi" => { "default_mode" => "truecolor", "modes" => %w[16 256 truecolor] },
      },
      "provenance" => {
        "upstream" => "pygments",
        "upstream_version" => style["pygments_version"].to_s,
        "pygments_name" => style["id"],
        "pygments_class" => style["class_name"],
        "source_file" => style["source_file"],
        "extraction" => "themes/tools/extract_pygments_themes.rb",
        "extracted_at" => "2026-12-18",
        "license" => "BSD-2-Clause",
        "attribution" => "Pygments style #{style['class_name']} (BSD-2-Clause); extracted to a Semalume theme",
        "pygments_notice" => true,
      },
    }
  end

  def main(argv)
    options = { mapping: DEFAULT_MAPPING, vocabulary: nil, out_dir: File.join(ROOT, "themes") }
    OptionParser.new do |parser|
      parser.on("--mapping PATH") { |value| options[:mapping] = value }
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--out-dir DIR") { |value| options[:out_dir] = value }
    end.parse!(argv)

    raise "--vocabulary PATH is required" if options[:vocabulary].nil?

    mapping = load_mapping(options[:mapping])
    rouge_keys = load_rouge_keys(ROUGE_MAPPING)
    vocabulary = JSON.parse(File.read(options[:vocabulary]))
    valid_roles = vocabulary["roles"].map { |role| role["name"] }
    unknown = mapping.values.uniq - valid_roles
    raise "mapping references unknown vocabulary roles: #{unknown.inspect}" unless unknown.empty?

    stdout, stderr, status = Open3.capture3("python3", "-c", PYGEN_DUMP)
    raise "pygments dump failed: #{stderr}" unless status.success?

    dump = JSON.parse(stdout)
    version = dump["version"]
    vocabulary_obj = Semalume::Vocabulary.load(options[:vocabulary])
    dump["styles"].each do |style|
      style["pygments_version"] = version
      envelope = extract_theme(style, mapping, rouge_keys, vocabulary)
      sealed = Semalume::CanonicalJSON.with_checksum(envelope)
      dsl = Semalume::ModelDSL.theme_to_dsl(sealed)
      path = File.join(options[:out_dir], "#{envelope['id']}.slt")
      compiled = Semalume::ModelDSL.compile_theme(dsl, vocabulary: vocabulary_obj, source_path: path)
      unless compiled["checksum"] == sealed["checksum"]
        raise "DSL roundtrip checksum mismatch for theme #{envelope['id']}: #{compiled['checksum']} != #{sealed['checksum']}"
      end

      File.write(path, dsl)
    end
    puts "wrote #{dump['styles'].size} Pygments theme DSL sources (Pygments #{version}) to #{options[:out_dir]}"
  end
end

ExtractPygmentsThemes.main(ARGV) if $PROGRAM_NAME == __FILE__
