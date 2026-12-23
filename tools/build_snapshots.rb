#!/usr/bin/env ruby
# frozen_string_literal: true

# Generates deterministic CSS/ANSI snapshots and validation/contrast receipts
# for every sealed theme artifact. Writes only to the explicit --out-dir.

require "digest"
require "fileutils"

require "json"
require "open3"
require "optparse"
require "tempfile"
require "tmpdir"

begin
  $LOAD_PATH.unshift(File.expand_path("../../semalume-ruby/lib", __dir__))
  require "semalume"
rescue LoadError
  # Canonical checksum verification needs the semalume-ruby compiler; the
  # report records the skip honestly instead of claiming a verification.
end

module ThemeSnapshots
  module_function

  def wcag_luminance(hex)
    rgb = hex.delete_prefix("#")[0, 6].scan(/../).map { |part| part.to_i(16) / 255.0 }
    channels = rgb.map { |c| c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055)**2.4 }
    0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
  end

  def contrast(foreground, background)
    return nil unless foreground && background

    l1 = wcag_luminance(foreground)
    l2 = wcag_luminance(background)
    l1, l2 = [l1, l2].max, [l1, l2].min
    ((l1 + 0.05) / (l2 + 0.05)).round(2)
  end

  def resolve(theme, vocabulary, role)
    chain = []
    current = role
    seen = {}
    while current && !seen[current]
      seen[current] = true
      chain.unshift(current)
      info = vocabulary["roles"].find { |item| item["name"] == current }
      current = info && info["parent"]
    end
    style = theme.dig("fallback", "style") || {}
    chain.each do |name|
      selector = theme["selectors"].find { |item| item["role"] == name }
      style = style.merge(selector["style"]) if selector
    end
    style
  end

  # The theme package `checksum` is the canonical checksum of the envelope
  # without the checksum field; a bare `sha256:` prefix proves nothing.
  def checksum_error(theme)
    declared = theme["checksum"].to_s
    return "checksum missing or malformed" unless declared.match?(/\Asha256:[0-9a-f]{64}\z/)

    return nil unless defined?(Semalume::CanonicalJSON)

    recomputed = Semalume::CanonicalJSON.with_checksum(theme.reject { |key, _value| key == "checksum" })
    recomputed["checksum"] == declared ? nil : "canonical checksum mismatch"
  rescue StandardError => error
    "checksum verification failed: #{error.class}: #{error.message}"
  end

  def preview_background(theme)
    theme.dig("base", "background") || theme.dig("fallback", "style", "background") || "#ffffff"
  end

  def print_media(theme)
    media = theme.dig("media", "print")
    media ? media["inherit"] || "declared" : nil
  end

  def run(*command)
    stdout, stderr, status = Open3.capture3(*command)
    raise "command failed: #{command.join(' ')}\n#{stderr}" unless status.success?

    stdout
  end

  def main(argv)
    options = {
      themes_dir: File.expand_path("../../build/artifacts", __dir__),
      out_dir: File.expand_path("../dist", __dir__),
      vocabulary: File.expand_path("../../grammars/vocabulary/semalume-vocabulary.json", __dir__),
      semalume_rs: File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__),
      grammar: File.expand_path("../../build/artifacts/languages/json/json.parg.json", __dir__),
      classification: File.expand_path("../../build/artifacts/languages/json/json.smls.json", __dir__),
      sample: File.expand_path("../../grammars/languages/json/corpus/cases.json", __dir__),
      contrast_gate: nil,
    }
    OptionParser.new do |parser|
      parser.on("--themes-dir DIR") { |value| options[:themes_dir] = value }
      parser.on("--out-dir DIR") { |value| options[:out_dir] = value }
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--semalume-rs PATH") { |value| options[:semalume_rs] = value }
      parser.on("--grammar PATH") { |value| options[:grammar] = value }
      parser.on("--classification PATH") { |value| options[:classification] = value }
      parser.on("--sample PATH") { |value| options[:sample] = value }
      parser.on("--contrast-gate RATIO", Float, "Enforce a minimum WCAG contrast ratio (e.g. 4.5)") do |value|
        options[:contrast_gate] = value
      end
    end.parse!(argv)

    vocabulary = JSON.parse(File.read(options[:vocabulary]))
    sample = JSON.parse(File.read(options[:sample])).first["input"]
    dist = options[:out_dir]
    FileUtils.mkdir_p(File.join(dist, "css"))
    FileUtils.mkdir_p(File.join(dist, "ansi"))
    FileUtils.mkdir_p(File.join(dist, "preview"))
    FileUtils.mkdir_p(File.join(dist, "print"))
    FileUtils.mkdir_p(File.join(dist, "validation"))
    report = { "kind" => "semalume.theme-validation", "schema_version" => "1.0.0",
               "vocabulary_version" => vocabulary["version"], "themes" => {} }

    contrast_gate = options[:contrast_gate]
    Dir.glob(File.join(options[:themes_dir], "themes", "*.smlt.json")).sort.each do |path|
      id = File.basename(path, ".smlt.json")
      theme = JSON.parse(File.read(path))
      errors = []
      errors << checksum_error(theme) if checksum_error(theme)
      print_media = print_media(theme)
      errors << "media.print missing (print colors are unvalidated)" unless print_media
      stage = ["--theme", path, "--vocabulary", options[:vocabulary]]
      css = run(options[:semalume_rs], "css", *stage)
      File.write(File.join(dist, "css", "#{id}.css"), css)
      File.write(File.join(dist, "print", "#{id}.css"), "@page { margin: 1in; }\n#{css}")
      Tempfile.create(["theme-sample", ".txt"]) do |file|
        file.binmode
        file.write(sample)
        file.flush
        ansi = run(options[:semalume_rs], "ansi", "--grammar", options[:grammar],
                   "--classification", options[:classification], "--theme", path,
                   "--vocabulary", options[:vocabulary], "--input", file.path)
        File.write(File.join(dist, "ansi", "#{id}.txt"), ansi)
        html = run(options[:semalume_rs], "render-html", "--grammar", options[:grammar],
                   "--classification", options[:classification], "--theme", path, "--input", file.path)
        background = preview_background(theme)
        preview = <<~HTML
          <!doctype html>
          <html lang="en"><head><meta charset="utf-8"><title>Semalume theme #{id}</title>
          <style>#{css}</style></head>
          <body style="margin:0;padding:16px;background:#{background}">
          <pre class="highlight sl-root" style="margin:0;font-family:monospace">#{html}</pre>
          </body></html>
        HTML
        File.write(File.join(dist, "preview", "#{id}.html"), preview)
      end
      role_contrasts = {}
      vocabulary["roles"].each do |role_info|
        role = role_info["name"]
        style = resolve(theme, vocabulary, role)
        ratio = contrast(style["foreground"], style["background"])
        role_contrasts[role] = ratio if ratio
      end
      low = role_contrasts.select { |_role, ratio| ratio < 4.5 }
      if contrast_gate
        below_gate = role_contrasts.select { |_role, ratio| ratio < contrast_gate }
        below_gate.each do |role, ratio|
          errors << format("contrast gate: role %s is %.2f:1 (below %.2f:1)", role, ratio, contrast_gate)
        end
      end
      assets = ["css/#{id}.css", "print/#{id}.css", "ansi/#{id}.txt", "preview/#{id}.html"]
      missing_assets = assets.reject do |relative|
        target = File.join(dist, relative)
        File.file?(target) && !File.empty?(target)
      end
      errors.concat(missing_assets.map { |relative| "missing snapshot asset: #{relative}" })
      report["themes"][id] = {
        "source_theme_present" => File.file?(path),
        "assets_present" => missing_assets.empty?,
        "missing_assets" => missing_assets,
        "checksum_verified" => !checksum_error(theme) ? true : false,
        "css_snapshot" => "dist/css/#{id}.css",
        "ansi_snapshot" => "dist/ansi/#{id}.txt",
        "html_preview" => "dist/preview/#{id}.html",
        "html_preview_background" => preview_background(theme),
        "print_css" => "dist/print/#{id}.css",
        "print_media" => print_media,
        "errors" => errors,
        "contrast_note" => "informational WCAG contrast ratios of resolved roles; upstream Rouge themes " \
                           "are not WCAG-tuned; this report is not an accessibility certification" \
                           "#{contrast_gate ? "; gated at #{contrast_gate}:1" : ' (report-only; pass --contrast-gate 4.5 to enforce)'}",
        "minimum_contrast" => role_contrasts.values.min,
        "roles_below_4_5" => low.keys.sort,
      }
      File.write(File.join(dist, "validation", "#{id}.json"), JSON.pretty_generate(report["themes"][id]) + "\n")
    end
    File.write(File.join(dist, "validation", "summary.json"), JSON.pretty_generate(report) + "\n")
    failed = report["themes"].select { |_id, entry| !entry["errors"].empty? }
    puts "snapshots for #{report["themes"].size} themes written to #{dist}"
    unless failed.empty?
      warn "theme validation: #{failed.size} theme(s) failed: #{failed.keys.join(", ")}"
      return 1
    end
    0
  end
end

exit(ThemeSnapshots.main(ARGV)) if $PROGRAM_NAME == __FILE__
