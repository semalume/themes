#!/usr/bin/env ruby
# frozen_string_literal: true

# Generates deterministic CSS/ANSI/preview/print snapshots and validation
# receipts for every compiled theme artifact. Writes only to the explicit
# --out-dir. Validation shares tools/lib/theme_validation.rb with the CI gate:
# strict schema/checksum/media/variant/swatch checks, resolved role contrast in
# HTML and print media, and the documented exception policy.

require "fileutils"
require "json"
require "open3"
require "optparse"
require "tempfile"

require_relative "lib/theme_validation"

module ThemeSnapshots
  ROOT = File.expand_path("..", __dir__)

  module_function

  def run(*command)
    stdout, stderr, status = Open3.capture3(*command)
    raise "command failed: #{command.join(' ')}\n#{stderr}" unless status.success?

    stdout
  end

  def main(argv)
    options = {
      themes_dir: File.expand_path("../../build/artifacts", __dir__),
      out_dir: File.join(ROOT, "dist"),
      vocabulary: File.expand_path("../../grammars/vocabulary/semalume-vocabulary.json", __dir__),
      schema: File.join(ROOT, "schema", "theme.schema.json"),
      allowlist: File.join(ROOT, "validation", "contrast-allowlist.json"),
      semalume_rs: File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__),
      grammar: File.expand_path("../../build/artifacts/languages/json/json.parg.json", __dir__),
      classification: File.expand_path("../../build/artifacts/languages/json/json.smls.json", __dir__),
      sample: File.expand_path("../../grammars/languages/json/corpus/cases.json", __dir__),
      contrast_gate: nil,
      aaa_target: nil,
      large_text_ui_threshold: nil,
    }
    OptionParser.new do |parser|
      parser.on("--themes-dir DIR") { |value| options[:themes_dir] = value }
      parser.on("--out-dir DIR") { |value| options[:out_dir] = value }
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--schema PATH") { |value| options[:schema] = value }
      parser.on("--allowlist PATH") { |value| options[:allowlist] = value }
      parser.on("--semalume-rs PATH") { |value| options[:semalume_rs] = value }
      parser.on("--grammar PATH") { |value| options[:grammar] = value }
      parser.on("--classification PATH") { |value| options[:classification] = value }
      parser.on("--sample PATH") { |value| options[:sample] = value }
      parser.on("--contrast-gate RATIO", Float, "Enforce a minimum WCAG contrast ratio (default: allowlist policy threshold or 4.5)") do |value|
        options[:contrast_gate] = value
      end
      parser.on("--aaa-target RATIO", Float, "WCAG AAA contrast target flagged per role/theme (default: allowlist policy or 7.0)") do |value|
        options[:aaa_target] = value
      end
      parser.on("--large-text-ui-threshold RATIO", Float,
                "Threshold for documented large-text/UI tiers (default: allowlist policy or 3.0)") do |value|
        options[:large_text_ui_threshold] = value
      end
    end.parse!(argv)

    vocabulary = ThemeValidation.load_vocabulary(options[:vocabulary])
    schema = ThemeValidation.load_schema(options[:schema])
    allowlist = ThemeValidation.load_allowlist(options[:allowlist])
    threshold = ThemeValidation.threshold_for(options[:contrast_gate], allowlist)
    aaa_target = ThemeValidation.aaa_target_for(options[:aaa_target], allowlist)
    large_threshold = ThemeValidation.large_text_ui_threshold_for(options[:large_text_ui_threshold], allowlist)
    sample = JSON.parse(File.read(options[:sample])).first["input"]

    paths = Dir.glob(File.join(options[:themes_dir], "themes", "*.smlt.json")).sort
    if paths.empty?
      warn "theme snapshots: no compiled theme packages found in #{options[:themes_dir]}/themes"
      return 1
    end

    dist = options[:out_dir]
    %w[css ansi preview print validation].each { |dir| FileUtils.mkdir_p(File.join(dist, dir)) }
    report = ThemeValidation.new_report(
      vocabulary, contrast_gate: threshold, allowlist: allowlist,
      aaa_target: aaa_target, large_text_ui_threshold: large_threshold
    )

    paths.each do |path|
      id = File.basename(path, ".smlt.json")
      theme = JSON.parse(File.read(path))
      stage = ["--theme", path, "--vocabulary", options[:vocabulary]]
      css = run(options[:semalume_rs], "css", *stage)
      File.write(File.join(dist, "css", "#{id}.css"), css)
      File.write(File.join(dist, "print", "#{id}.css"), "@page { margin: 1in; }\n#{css}")
      preliminary = ThemeValidation.validate_theme(
        theme: theme, id: id, vocabulary: vocabulary, schema: schema, allowlist: allowlist,
        contrast_gate: threshold, aaa_target: aaa_target, large_text_ui_threshold: large_threshold
      )
      accessibility = ThemeValidation.accessibility_section_html(preliminary["receipt"])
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
        background = ThemeValidation.preview_background(theme)
        preview = <<~HTML
          <!doctype html>
          <html lang="en"><head><meta charset="utf-8"><title>Semalume theme #{id}</title>
          <style>#{css}</style></head>
          <body style="margin:0;padding:16px;background:#{background}">
          <pre class="highlight sl-root" style="margin:0;font-family:monospace">#{html}</pre>
          #{accessibility}
          </body></html>
        HTML
        File.write(File.join(dist, "preview", "#{id}.html"), preview)
      end
      result = ThemeValidation.validate_theme(
        theme: theme, id: id, vocabulary: vocabulary, schema: schema, allowlist: allowlist,
        contrast_gate: threshold, aaa_target: aaa_target, large_text_ui_threshold: large_threshold,
        assets_dir: dist
      )
      report["themes"][id] = ThemeValidation.receipt_summary(result["receipt"])
      File.write(File.join(dist, "validation", "#{id}.json"), ThemeValidation.receipt_json(result["receipt"]))
    end

    ThemeValidation.finalize_report(report)
    File.write(File.join(dist, "validation", "summary.json"), JSON.pretty_generate(report) + "\n")

    allowlist_errors = ThemeValidation.allowlist_theme_errors(allowlist, report["themes"].keys)
    failed = report["themes"].select { |_id, receipt| !receipt["errors"].empty? }
    puts "snapshots for #{report["themes"].size} themes written to #{dist}"
    puts "validation: #{failed.size} theme(s) failing, #{report["summary"]["roles_below_threshold"]} roles below gate, " \
         "minimum gated contrast #{report["summary"]["gated_minimum_contrast"]}"
    unless allowlist_errors.empty?
      warn allowlist_errors.join("\n")
    end
    unless failed.empty?
      failed.keys.sort.each do |id|
        failed[id]["errors"].each { |error| warn "#{id}: #{error}" }
      end
      warn "theme validation: #{failed.size} theme(s) failed: #{failed.keys.sort.join(', ')}"
    end
    return 1 if !failed.empty? || !allowlist_errors.empty?

    0
  end
end

exit(ThemeSnapshots.main(ARGV)) if $PROGRAM_NAME == __FILE__
