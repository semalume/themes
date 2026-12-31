#!/usr/bin/env ruby
# frozen_string_literal: true

# Exports a compiled Semalume theme package (.smlt.json) or theme DSL source
# (.slt) to VS Code/TextMate-compatible theme formats and CSS variables
# through the versioned role <-> scope mapping (mapping/bridge.json):
#
#   --format vscode    VS Code colour theme JSON (tokenColors + editor colors)
#   --format textmate  TextMate .tmTheme XML plist
#   --format css       CSS custom properties + role classes
#   --format all       all three (default)
#
# Every export carries provenance and mapping metadata, reports unmapped
# roles and approximated style properties explicitly (stderr plus an optional
# JSON manifest via --report PATH), and is deterministic for a given input.

require "date"
require "fileutils"
require "json"
require "optparse"
require_relative "lib/theme_bridge"

module ExportTheme
  ROOT = File.expand_path("..", __dir__)
  FORMATS = %w[vscode textmate css].freeze

  module_function

  def write_artifact(path, content)
    prefix = "export_theme: refusing to write empty artifact #{path}"
    raise "#{prefix}" if content.to_s.empty?

    File.write(path, content)
    path
  end

  def main(argv)
    options = {
      out_dir: File.join(ROOT, "dist", "export"),
      format: "all",
      manifest: ThemeBridge::DEFAULT_MANIFEST,
      mapping: nil,
      vocabulary: ThemeImport.default_vocabulary_path,
      name: nil,
      report: nil,
      exported_at: nil,
    }
    OptionParser.new do |parser|
      parser.on("--input PATH", "Compiled theme (.smlt.json) or theme source (.slt)") { |value| options[:input] = value }
      parser.on("--out-dir DIR", "Output directory (default: dist/export)") { |value| options[:out_dir] = value }
      parser.on("--format FORMAT", "vscode, textmate, css, or all") { |value| options[:format] = value }
      parser.on("--mapping-manifest PATH", "Versioned bridge mapping manifest (default: mapping/bridge.json)") do |value|
        options[:manifest] = value
      end
      parser.on("--mapping PATH", "Override TextMate scope mapping TSV (custom mapping)") { |value| options[:mapping] = value }
      parser.on("--vocabulary PATH", "semalume-vocabulary.json") { |value| options[:vocabulary] = value }
      parser.on("--name NAME", "Override theme display name") { |value| options[:name] = value }
      parser.on("--report PATH", "Write a semalume.theme-export-report JSON manifest") { |value| options[:report] = value }
      parser.on("--exported-at DATE", "Record an export date in artifacts/report (default: omitted)") { |value| options[:exported_at] = value }
      parser.on("--help") do
        puts "export_theme: export a Semalume theme to VS Code JSON, TextMate .tmTheme, and CSS variables"
        exit 0
      end
    end.parse!(argv)

    raise "--input PATH is required" unless options[:input]

    formats = options[:format] == "all" ? FORMATS : [options[:format]]
    unknown = formats - FORMATS
    raise "--format must be one of all, #{FORMATS.join(', ')}" unless unknown.empty?

    manifest = ThemeBridge.load_manifest(options[:manifest])
    vocabulary = ThemeValidation.load_vocabulary(options[:vocabulary])
    theme, source_kind = ThemeBridge.load_theme(options[:input], options[:vocabulary])
    result = ThemeBridge.export(
      theme: theme, vocabulary: vocabulary, manifest: manifest,
      mapping_path: options[:mapping], name: options[:name], exported_at: options[:exported_at]
    )

    out_dir = options[:out_dir]
    FileUtils.mkdir_p(out_dir)
    filenames = {
      "vscode" => "#{theme['id']}.vscode.json",
      "textmate" => "#{theme['id']}.tmTheme",
      "css" => "#{theme['id']}.variables.css",
    }
    written = {}
    formats.each do |format|
      path = File.join(out_dir, filenames.fetch(format))
      write_artifact(path, result["artifacts"].fetch(format))
      written[format] = filenames.fetch(format)
    end

    report = result["report"].merge(
      "source_file" => File.basename(options[:input]),
      "source_kind" => source_kind,
      "formats" => written
    )
    if options[:report]
      report_path = File.expand_path(options[:report])
      FileUtils.mkdir_p(File.dirname(report_path))
      File.write(report_path, "#{JSON.pretty_generate(report)}\n")
    end
    if report["lossy"]
      warn "export_theme: export losses (#{ThemeImport.loss_summary(report['losses'])}) for #{theme['id']}"
    end
    puts "exported #{options[:input]} -> #{written.values.join(', ')} in #{out_dir} " \
         "(#{report.dig('counts', 'roles_exported')} selectors)"
    0
  end
end

exit(ExportTheme.main(ARGV)) if $PROGRAM_NAME == __FILE__
