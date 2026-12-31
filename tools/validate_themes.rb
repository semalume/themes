#!/usr/bin/env ruby
# frozen_string_literal: true

# CI validation gate for compiled theme packages. Runs without semalume-rs or
# language artifacts: validates every compiled semalume.theme package strictly
# against schema/theme.schema.json, verifies canonical checksums, media and
# variant coverage, palette swatches, resolved WCAG contrast across HTML,
# print and ANSI projections for every vocabulary role (gated at
# --contrast-gate with documented exceptions/tiers in
# validation/contrast-allowlist.json, AAA target flagged per role), and that
# committed dist/ snapshots match the theme packages. Writes receipts to
# --out-dir; any failure exits non-zero.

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
      aaa_target: nil,
      large_text_ui_threshold: nil,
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
      parser.on("--contrast-gate RATIO", Float, "Minimum WCAG AA contrast ratio (default: allowlist policy threshold or 4.5)") do |value|
        options[:contrast_gate] = value
      end
      parser.on("--aaa-target RATIO", Float, "WCAG AAA contrast target flagged per role/theme (default: allowlist policy or 7.0)") do |value|
        options[:aaa_target] = value
      end
      parser.on("--large-text-ui-threshold RATIO", Float,
                "Threshold for documented large-text/UI tiers (default: allowlist policy or 3.0)") do |value|
        options[:large_text_ui_threshold] = value
      end
      parser.on("--assets-dir DIR", "Committed dist snapshot assets to validate") { |value| options[:assets_dir] = value }
      parser.on("--out-dir DIR", "Receipt output directory") { |value| options[:out_dir] = value }
    end.parse!(argv)

    vocabulary = ThemeValidation.load_vocabulary(options[:vocabulary])
    schema = ThemeValidation.load_schema(options[:schema])
    allowlist = ThemeValidation.load_allowlist(options[:allowlist])
    threshold = ThemeValidation.threshold_for(options[:contrast_gate], allowlist)
    aaa_target = ThemeValidation.aaa_target_for(options[:aaa_target], allowlist)
    large_threshold = ThemeValidation.large_text_ui_threshold_for(options[:large_text_ui_threshold], allowlist)

    paths = Dir.glob(File.join(options[:themes_dir], "themes", "*.smlt.json")).sort
    if paths.empty?
      warn "theme validation: no compiled theme packages found in #{options[:themes_dir]}/themes"
      return 1
    end

    report = ThemeValidation.new_report(
      vocabulary, contrast_gate: threshold, allowlist: allowlist,
      aaa_target: aaa_target, large_text_ui_threshold: large_threshold
    )
    FileUtils.mkdir_p(options[:out_dir])
    paths.each do |path|
      id = File.basename(path, ".smlt.json")
      theme = JSON.parse(File.read(path))
      result = ThemeValidation.validate_theme(
        theme: theme, id: id, vocabulary: vocabulary, schema: schema,
        allowlist: allowlist, contrast_gate: threshold, aaa_target: aaa_target,
        large_text_ui_threshold: large_threshold, assets_dir: options[:assets_dir]
      )
      report["themes"][id] = ThemeValidation.receipt_summary(result["receipt"])
      File.write(File.join(options[:out_dir], "#{id}.json"), ThemeValidation.receipt_json(result["receipt"]))
    end
    ThemeValidation.finalize_report(report)
    File.write(File.join(options[:out_dir], "summary.json"), JSON.pretty_generate(report) + "\n")

    allowlist_errors = ThemeValidation.allowlist_theme_errors(allowlist, report["themes"].keys)
    failed = report["themes"].select { |_id, receipt| !receipt["errors"].empty? }
    summary = report["summary"]
    puts "validated #{summary['themes']} themes: #{summary['themes_with_errors']} failing, " \
         "#{summary['roles_total']} roles (#{summary['roles_passed']} pass AA, " \
         "#{summary['roles_meeting_aaa']} meet AAA, #{summary['roles_below_threshold']} below gate; " \
         "all allowlisted: #{summary['contrast_gate_passed']}), " \
         "minimum gated contrast #{summary['gated_minimum_contrast']}, " \
         "#{summary['themes_meeting_aaa']} theme(s) meet AAA"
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
