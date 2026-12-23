#!/usr/bin/env ruby
# frozen_string_literal: true

# Importer tests: runs the TextMate/VS Code and Prism importers against the
# fixture themes, verifies the emitted .slt compiles to the expected semantic
# role styles, checks provenance and role coverage, and (when a semalume-rs
# binary and build/artifacts tree are available) renders a sample document to
# HTML and CSS with the imported theme.

require "json"
require "optparse"
require "open3"
require "tmpdir"
require_relative "lib/theme_import"

module TestThemeImporters
  ROOT = File.expand_path("..", __dir__)
  FIXTURES = File.join(ROOT, "fixtures")

  module_function

  def run_importer(script, args)
    stdout, stderr, status = Open3.capture3("ruby", File.join(ROOT, "tools", script), *args)
    raise "#{script} failed: #{stderr}\n#{stdout}" unless status.success?

    stdout
  end

  def compile_slt(path, vocabulary)
    Semalume::ModelDSL.compile_theme(File.read(path), vocabulary: vocabulary, source_path: path)
  end

  def selector_map(theme)
    theme["selectors"].each_with_object({}) do |selector, out|
      key = ([selector["role"]] + Array(selector["modifiers"])).join("+")
      out[key] = selector
    end
  end

  def expect(condition, message, failures)
    failures << message unless condition
  end

  def check_fixture(script:, input:, id:, vocabulary:, out_dir:, failures:, report: nil)
    dsl_path = File.join(out_dir, "#{id}.slt")
    args = [
      "--input", input,
      "--out-dir", out_dir,
      "--id", id,
      "--license", "CC0-1.0",
      "--extracted-at", "2026-12-19",
      "--vocabulary", vocabulary.path,
    ]
    args += ["--report", report] if report
    run_importer(script, args)
    expect(File.file?(dsl_path), "#{id}: .slt emitted", failures)
    return nil unless File.file?(dsl_path)

    dsl = File.read(dsl_path)
    expect(dsl.include?("semalume_theme \"#{id}\" {"), "#{id}: DSL header", failures)
    compile_slt(dsl_path, vocabulary)
  end

  def render_check(theme, binary:, artifacts_dir:, failures:)
    json_dir = File.join(artifacts_dir, "languages", "json")
    grammar = File.join(json_dir, "json.parg.json")
    classification = File.join(json_dir, "json.smls.json")
    vocabulary_json = File.join(artifacts_dir, "vocabulary.json")
    return unless File.executable?(binary) && File.file?(grammar) && File.file?(classification)

    Dir.mktmpdir("semalume-theme-render") do |dir|
      theme_path = File.join(dir, "theme.smlt.json")
      sample_path = File.join(dir, "sample.json")
      File.write(theme_path, JSON.pretty_generate(theme))
      File.write(sample_path, "{\"a\": \"b\"}")
      stdout, stderr, status = Open3.capture3(
        binary, "render-html",
        "--grammar", grammar, "--classification", classification,
        "--theme", theme_path, "--input", sample_path
      )
      expect(
        status.success? && stdout.include?("sl-"),
        "#{theme['id']}: render-html produces styled spans (#{stderr.strip})",
        failures
      )
      css, css_err, css_status = Open3.capture3(
        binary, "css", "--theme", theme_path, "--vocabulary", vocabulary_json
      )
      expect(
        css_status.success? && css.include?(".sl-"),
        "#{theme['id']}: css projection emits selector classes (#{css_err.strip})",
        failures
      )
    end
  end

  def main(argv)
    options = {
      vocabulary: ThemeImport.default_vocabulary_path,
      render_bin: File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__),
      artifacts_dir: File.expand_path("../../build/artifacts", __dir__),
    }
    OptionParser.new do |parser|
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--render-bin PATH") { |value| options[:render_bin] = value }
      parser.on("--artifacts-dir DIR") { |value| options[:artifacts_dir] = value }
    end.parse!(argv)

    vocabulary = Semalume::Vocabulary.load(options[:vocabulary])
    failures = []

    [["prism-tokens.tsv", "prism"], ["textmate-scopes.tsv", "textmate"]].each do |name, label|
      path = ThemeImport.default_mapping(name)
      expect(path.start_with?(ThemeImport.grammars_root), "#{label}: mapping sourced from grammars root (#{path})", failures)
      expect(File.file?(path), "#{label}: shared mapping exists at #{path}", failures)
      expect(!File.exist?(File.join(ROOT, "mapping", name)), "#{label}: no duplicate mapping table in themes/mapping", failures)
    end

    Dir.mktmpdir("semalume-theme-import") do |out_dir|
      tmtheme = check_fixture(
        script: "import_tmtheme.rb",
        input: File.join(FIXTURES, "textmate", "example.tmTheme"),
        id: "tmtheme.example",
        vocabulary: vocabulary,
        out_dir: out_dir,
        failures: failures
      )
      if tmtheme
        map = selector_map(tmtheme)
        expect(tmtheme["name"] == "Example", "tmtheme: name", failures)
        expect(tmtheme["base"] == { "foreground" => "#d4d4d4", "background" => "#1e1e1e" }, "tmtheme: base colours", failures)
        expect(map.dig("comment", "style", "foreground") == "#6a9955", "tmtheme: comment foreground", failures)
        expect(map.dig("comment", "style", "italic") == true, "tmtheme: comment italic", failures)
        expect(map.dig("comment.line", "style", "foreground") == "#7f848e", "tmtheme: comment.line foreground", failures)
        expect(map.dig("comment.line", "style", "bold") == true, "tmtheme: comment.line merged bold", failures)
        expect(map.dig("keyword", "style", "foreground") == "#569cd6", "tmtheme: keyword foreground", failures)
        expect(map.dig("string", "style", "foreground") == "#ce9178", "tmtheme: string foreground", failures)
        expect(map.dig("entity.name.function", "style", "foreground") == "#dcdcaa", "tmtheme: function (longest-prefix) ", failures)
        expect(map.dig("number", "style", "foreground") == "#b5cea8", "tmtheme: number foreground", failures)
        expect(map.dig("entity.name.class", "style", "foreground") == "#4ec9b0", "tmtheme: class foreground", failures)
        expect(map.dig("entity.name.type", "style", "foreground") == "#4ec9b0", "tmtheme: type foreground", failures)
        expect(map.dig("entity.name.attribute", "style", "foreground") == "#9cdcfe", "tmtheme: attribute foreground", failures)
        expect(map.dig("invalid", "style", "foreground") == "#f44747", "tmtheme: invalid foreground", failures)
        expect(map.dig("invalid", "style", "underline") == true, "tmtheme: invalid underline", failures)
        expect(tmtheme.dig("provenance", "upstream") == "textmate", "tmtheme: provenance upstream", failures)
        expect(tmtheme.dig("provenance", "license") == "CC0-1.0", "tmtheme: provenance license", failures)
        expect(tmtheme["fallback"]["role"] == "text", "tmtheme: fallback role", failures)
        render_check(tmtheme, binary: options[:render_bin], artifacts_dir: options[:artifacts_dir], failures: failures)
      end

      vscode = check_fixture(
        script: "import_tmtheme.rb",
        input: File.join(FIXTURES, "vscode", "example.json"),
        id: "vscode.example",
        vocabulary: vocabulary,
        out_dir: out_dir,
        failures: failures
      )
      if vscode
        map = selector_map(vscode)
        expect(vscode["base"] == { "foreground" => "#abb2bf", "background" => "#282c34" }, "vscode: base colours", failures)
        expect(map.dig("comment", "style", "foreground") == "#5c6370", "vscode: comment foreground", failures)
        expect(map.dig("comment", "style", "italic") == true, "vscode: comment italic", failures)
        expect(map.dig("keyword", "style", "foreground") == "#c678dd", "vscode: keyword foreground", failures)
        expect(map.dig("string", "style", "foreground") == "#98c379", "vscode: string foreground", failures)
        expect(map.dig("entity.name.function", "style", "foreground") == "#61afef", "vscode: function foreground", failures)
        expect(map.dig("number", "style", "foreground") == "#d19a66", "vscode: number foreground", failures)
        expect(map.dig("entity.name.tag", "style", "foreground") == "#e06c75", "vscode: tag foreground", failures)
        expect(vscode.dig("provenance", "upstream") == "vscode", "vscode: provenance upstream", failures)
        render_check(vscode, binary: options[:render_bin], artifacts_dir: options[:artifacts_dir], failures: failures)
      end

      included = check_fixture(
        script: "import_tmtheme.rb",
        input: File.join(FIXTURES, "vscode", "example-include.json"),
        id: "vscode.example-extended",
        vocabulary: vocabulary,
        out_dir: out_dir,
        failures: failures
      )
      if included
        map = selector_map(included)
        expect(included["base"]["foreground"] == "#e6e6e6", "vscode include: merged foreground", failures)
        expect(included["base"]["background"] == "#282c34", "vscode include: inherited background", failures)
        expect(map.dig("keyword", "style", "foreground") == "#ff00ff", "vscode include: keyword override", failures)
        expect(map.dig("keyword", "style", "bold") == true, "vscode include: keyword bold", failures)
        expect(map.dig("keyword.type", "style", "foreground") == "#c678dd", "vscode include: inherited storage.type", failures)
      end

      prism = check_fixture(
        script: "import_prism.rb",
        input: File.join(FIXTURES, "prism", "example.css"),
        id: "prism.example",
        vocabulary: vocabulary,
        out_dir: out_dir,
        failures: failures
      )
      if prism
        map = selector_map(prism)
        expect(prism["base"] == { "foreground" => "#f8f8f2", "background" => "#272822" }, "prism: base colours", failures)
        expect(map.dig("comment", "style", "foreground") == "#8292a2", "prism: comment foreground", failures)
        expect(map.dig("comment", "style", "italic") == true, "prism: comment italic", failures)
        expect(map.dig("keyword", "style", "foreground") == "#66d9ef", "prism: keyword foreground", failures)
        expect(map.dig("number", "style", "foreground") == "#ae81ff", "prism: number foreground", failures)
        expect(map.dig("string", "style", "foreground") == "#a6e22e", "prism: string foreground", failures)
        expect(map.dig("entity.name.function", "style", "foreground") == "#a6e22e", "prism: function foreground", failures)
        expect(map.dig("entity.name.function", "style", "bold") == true, "prism: function bold", failures)
        expect(map.dig("entity.name.tag", "style", "foreground") == "#f92672", "prism: tag foreground", failures)
        expect(map.dig("operator", "style", "foreground") == "#f8f8f2", "prism: operator foreground", failures)
        expect(map.dig("entity.name.class", "style", "bold") == true, "prism: class-name bold", failures)
        expect(prism.dig("provenance", "upstream") == "prism", "prism: provenance upstream", failures)
        expect(prism["selectors"].length >= 15, "prism: selector coverage (#{prism['selectors'].length})", failures)
        render_check(prism, binary: options[:render_bin], artifacts_dir: options[:artifacts_dir], failures: failures)
      end

      lossy_prism_report = File.join(out_dir, "prism.lossy.report.json")
      lossy_prism = check_fixture(
        script: "import_prism.rb",
        input: File.join(FIXTURES, "prism", "lossy.css"),
        id: "prism.lossy",
        vocabulary: vocabulary,
        out_dir: out_dir,
        failures: failures,
        report: lossy_prism_report
      )
      if lossy_prism
        map = selector_map(lossy_prism)
        expect(map.dig("keyword", "style", "foreground") == "#c678dd", "prism lossy: valid selector imported", failures)
        expect(map.dig("comment", "style", "foreground") == "#000000", "prism lossy: dropped colour falls back to base", failures)
        expect(lossy_prism["base"] == { "foreground" => "#000000", "background" => "#ffffff" }, "prism lossy: defaulted base", failures)
        expect(!lossy_prism["palette"].empty?, "prism lossy: palette populated", failures)
        if File.file?(lossy_prism_report)
          report = JSON.parse(File.read(lossy_prism_report))
          losses = report["losses"]
          expect(report["kind"] == "semalume.theme-import-report", "prism lossy: report kind", failures)
          expect(report["lossy"] == true, "prism lossy: report lossy flag", failures)
          expect(losses.dig("skipped_selectors", "by_reason", "descendant-selector") == 1, "prism lossy: descendant selector reported", failures)
          expect(losses.dig("skipped_selectors", "by_reason", "non-token-selector") == 1, "prism lossy: non-token selector reported", failures)
          expect(Array(losses.dig("unmapped_tokens", "examples")).include?("weird-token"), "prism lossy: unmapped token reported", failures)
          expect(losses.dig("unsupported_colors", "by_reason", "hsl") == 1, "prism lossy: hsl() colour reported", failures)
          expect(losses.dig("unsupported_colors", "by_reason", "custom-property") == 1, "prism lossy: var() colour reported", failures)
          expect(losses.dig("unsupported_colors", "by_reason", "named-color") == 1, "prism lossy: named colour reported", failures)
        else
          expect(false, "prism lossy: report written", failures)
        end
      end

      lossy_tm_report = File.join(out_dir, "vscode.lossy.report.json")
      lossy_tm = check_fixture(
        script: "import_tmtheme.rb",
        input: File.join(FIXTURES, "vscode", "lossy.json"),
        id: "vscode.lossy",
        vocabulary: vocabulary,
        out_dir: out_dir,
        failures: failures,
        report: lossy_tm_report
      )
      if lossy_tm
        map = selector_map(lossy_tm)
        expect(map.dig("comment.line", "style", "foreground") == "#6a9955", "tmtheme lossy: descendant scope last component still mapped", failures)
        expect(map.dig("keyword", "style", "foreground") == "#c678dd", "tmtheme lossy: valid scope imported", failures)
        expect(!lossy_tm["palette"].empty?, "tmtheme lossy: palette populated", failures)
        if File.file?(lossy_tm_report)
          report = JSON.parse(File.read(lossy_tm_report))
          losses = report["losses"]
          expect(report["kind"] == "semalume.theme-import-report", "tmtheme lossy: report kind", failures)
          expect(report["lossy"] == true, "tmtheme lossy: report lossy flag", failures)
          expect(losses.dig("scope_context_dropped", "by_reason", "descendant-scope") == 1, "tmtheme lossy: descendant scope reported", failures)
          expect(Array(losses.dig("unmapped_scopes", "examples")).include?("mystery.scope"), "tmtheme lossy: unmapped scope reported", failures)
          expect(losses.dig("ignored_semantic_token_colors", "count") == 2, "tmtheme lossy: semanticTokenColors reported", failures)
          expect(losses.dig("defaulted_base", "count") == 2, "tmtheme lossy: defaulted base reported", failures)
        else
          expect(false, "tmtheme lossy: report written", failures)
        end
      end

      [tmtheme, vscode, included, prism, lossy_prism, lossy_tm].compact.each do |theme|
        expect(!theme["palette"].empty?, "#{theme['id']}: palette populated", failures)
        theme["selectors"].each do |selector|
          expect(
            vocabulary.role?(selector["role"]),
            "#{theme['id']}: selector role #{selector['role']} is a vocabulary role",
            failures
          )
        end
      end
    end

    if failures.empty?
      puts "Theme importer tests: all checks passed"
      exit 0
    else
      warn "Theme importer test failures:"
      failures.each { |failure| warn "  - #{failure}" }
      exit 1
    end
  end
end

TestThemeImporters.main(ARGV) if $PROGRAM_NAME == __FILE__
