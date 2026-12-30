#!/usr/bin/env ruby
# frozen_string_literal: true

# CI validation gate for compiled theme packages. Runs without semalume-rs or
# language artifacts: validates every compiled semalume.theme package strictly
# against schema/theme.schema.json, verifies canonical checksums, media and
# variant coverage, palette swatches, resolved WCAG contrast in HTML and print
# media (gated at --contrast-gate with documented exceptions in
# validation/contrast-allowlist.json), and that committed dist/ snapshots match
# the theme packages. Writes receipts to --out-dir; any failure exits non-zero.

require "json"
require "fileutils"
require "optparse"

require_relative "lib/theme_validation"

module ValidateThemes
  ROOT = File.expand_path("..", __dir__)

  module_function

  def main(argv)
    options = {
      themes_dir: File.expand_path("../../build/artifacts", __dir__),
      vocabulary: File.expand_path("../../grammars/vocabulary/semalume-vocabulary.json", __dir__),
      schema: File.join(ROOT, "schema", "theme.schema.json"),
      allowlist: File.join(ROOT, "validation", "contrast-allowlist.json"),
      contrast_gate: nil,
      assets_dir: File.join(ROOT, "dist"),
      out_dir: File.join(ROOT, "dist", "validation"),
    }
    OptionParser.new do |parser|
      parser.on("--themes-dir DIR", "Build artifacts root containing themes/*.smlt.json") do |value|
        options[:themes_dir] = value
      end
      parser.on("--vocabulary PATH", "semalume-vocabulary.json") { |value| options[:vocabulary] = value }
      parser.on("--schema PATH", "Theme artifact JSON schema") { |value| options[:schema] = value }
      parser.on("--allowlist PATH", "Documented contrast/swatch exception policy") { |value| options[:allowlist] = value }
      parser.on("--contrast-gate RATIO", Float, "Minimum WCAG contrast ratio (default: allowlist policy threshold or 4.5)") do |value|
        options[:contrast_gate] = value
      end
      parser.on("--assets-dir DIR", "Committed dist snapshot assets to validate") { |value| options[:assets_dir] = value }
      parser.on("--out-dir DIR", "Receipt output directory") { |value| options[:out_dir] = value }
    end.parse!(argv)

    vocabulary = ThemeValidation.load_vocabulary(options[:vocabulary])
    schema = ThemeValidation.load_schema(options[:schema])
    allowlist = ThemeValidation.load_allowlist(options[:allowlist])
    threshold = ThemeValidation.threshold_for(options[:contrast_gate], allowlist)

    paths = Dir.glob(File.join(options[:themes_dir], "themes", "*.smlt.json")).sort
    if paths.empty?
      warn "theme validation: no compiled theme packages found in #{options[:themes_dir]}/themes"
      return 1
    end

    report = ThemeValidation.new_report(vocabulary, contrast_gate: threshold, allowlist: allowlist)
    FileUtils.mkdir_p(options[:out_dir])
    paths.each do |path|
      id = File.basename(path, ".smlt.json")
      theme = JSON.parse(File.read(path))
      result = ThemeValidation.validate_theme(
        theme: theme, id: id, vocabulary: vocabulary, schema: schema,
        allowlist: allowlist, contrast_gate: threshold, assets_dir: options[:assets_dir]
      )
      report["themes"][id] = result["receipt"]
      File.write(File.join(options[:out_dir], "#{id}.json"), JSON.pretty_generate(result["receipt"]) + "\n")
    end
    ThemeValidation.finalize_report(report)
    File.write(File.join(options[:out_dir], "summary.json"), JSON.pretty_generate(report) + "\n")

    allowlist_errors = ThemeValidation.allowlist_theme_errors(allowlist, report["themes"].keys)
    failed = report["themes"].select { |_id, receipt| !receipt["errors"].empty? }
    summary = report["summary"]
    puts "validated #{summary['themes']} themes: #{summary['themes_with_errors']} failing, " \
         "#{summary['roles_below_4_5']} roles below 4.5 (all allowlisted: #{summary['contrast_gate_passed']}), " \
         "minimum contrast #{summary['minimum_contrast']}"
    unless allowlist_errors.empty?
      warn allowlist_errors.join("\n")
    end
    unless failed.empty?
      failed.keys.sort.each do |id|
        failed[id]["errors"].each { |error| warn "#{id}: #{error}" }
      end
      warn "theme validation: #{failed.size} theme(s) failed"
    end
    return 1 if !failed.empty? || !allowlist_errors.empty?

    0
  end
end

exit(ValidateThemes.main(ARGV)) if $PROGRAM_NAME == __FILE__
