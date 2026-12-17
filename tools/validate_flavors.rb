#!/usr/bin/env ruby
# frozen_string_literal: true

# Verifies document-style flavor themes (derived themes: semalume_theme
# "flavor" { extends "<base>" ... }) change appearance deterministically across
# every presentation medium without touching grammars/classification: one
# flavor underlines a role while another bolds/recolors it (HTML+CSS, ANSI,
# medium-neutral presentation, LaTeX, PDF, DOCX).

require "json"
require "open3"
require "optparse"
require "tempfile"
require "tmpdir"

module ValidateFlavors
  module_function

  def run(*command)
    stdout, stderr, status = Open3.capture3(*command)
    raise "failed: #{command.join(' ')}\n#{stderr}" unless status.success?

    stdout
  end

  def main(argv)
    options = {
      themes_dir: File.expand_path("../../build/artifacts/themes", __dir__),
      vocabulary: File.expand_path("../../grammars/vocabulary/semalume-vocabulary.json", __dir__),
      semalume_rs: File.expand_path("../../semalume-rs/target/release/semalume-rs", __dir__),
      grammar: File.expand_path("../../build/artifacts/languages/json/json.parg.json", __dir__),
      classification: File.expand_path("../../build/artifacts/languages/json/json.smls.json", __dir__),
    }
    OptionParser.new do |parser|
      parser.on("--themes-dir DIR") { |value| options[:themes_dir] = value }
      parser.on("--vocabulary PATH") { |value| options[:vocabulary] = value }
      parser.on("--semalume-rs PATH") { |value| options[:semalume_rs] = value }
      parser.on("--grammar PATH") { |value| options[:grammar] = value }
      parser.on("--classification PATH") { |value| options[:classification] = value }
    end.parse!(argv)

    base_theme = File.join(options[:themes_dir], "github.smlt.json")
    flavor_a = File.join(options[:themes_dir], "example-flavor.smlt.json")
    flavor_b = File.join(options[:themes_dir], "bold-flavor.smlt.json")

    base_css = run(options[:semalume_rs], "css", "--theme", base_theme, "--vocabulary", options[:vocabulary])
    css_a = run(options[:semalume_rs], "css", "--theme", flavor_a, "--vocabulary", options[:vocabulary])
    css_b = run(options[:semalume_rs], "css", "--theme", flavor_b, "--vocabulary", options[:vocabulary])
    raise "base css unexpectedly styled keyword-constant as bold" if base_css.include?(".sl-keyword-constant{color:#0550ae;background-color:#f6f8fa;font-weight:bold}")
    raise "flavor A missing underline override" unless css_a.include?(".sl-string-quoted-double{color:#cc0000;background-color:#f6f8fa;font-weight:bold;font-style:italic;font-family:monospace;text-decoration:underline}")
    raise "flavor B missing bold+color override" unless css_b.include?(".sl-string-quoted-double{color:#aa0000;background-color:#f6f8fa;font-weight:bold}")
    raise "flavors did not differ" if css_a == css_b

    sample = Tempfile.new(["flavor-sample", ".json"])
    sample.write("{\"a\": [1, true], \"b\": \"x\"}\n")
    sample.close
    common = ["--grammar", options[:grammar], "--classification", options[:classification],
              "--theme", flavor_a, "--vocabulary", options[:vocabulary], "--input", sample.path]
    common_a = common
    common_b = common.dup
    common_b[common_b.index(flavor_a)] = flavor_b

    presentation_a = JSON.parse(run(options[:semalume_rs], "present", *common_a))
    presentation_b = JSON.parse(run(options[:semalume_rs], "present", *common_b))
    string_span_a = presentation_a["spans"].find { |span| span["role"] == "string.quoted.double" }
    string_span_b = presentation_b["spans"].find { |span| span["role"] == "string.quoted.double" }
    raise "presentation A missing underline" unless string_span_a.dig("style", "underline") == true
    raise "presentation A missing italic" unless string_span_a.dig("style", "italic") == true
    raise "presentation B missing bold" unless string_span_b.dig("style", "bold") == true
    raise "presentation B missing recolor" unless string_span_b.dig("style", "foreground") == "#aa0000"
    media = presentation_a["media"] || []
    raise "presentation media list incomplete" unless %w[pdf docx latex].all? { |medium| media.include?(medium) }

    ansi_a = run(options[:semalume_rs], "ansi", *common_a)
    ansi_b = run(options[:semalume_rs], "ansi", *common_b)
    raise "ansi A missing underline SGR" unless ansi_a.include?("\e[") && ansi_a.include?(";4")
    raise "ansi B missing bold+truecolor" unless ansi_b.include?("38;2;170;0;0") && ansi_b.include?(";1")

    latex_a = run(options[:semalume_rs], "latex", *common_a)
    latex_b = run(options[:semalume_rs], "latex", *common_b)
    raise "latex A missing underline" unless latex_a.include?("\\underline{") && latex_a.include?("\\textit{")
    raise "latex B missing bold+recolor" unless latex_b.include?("\\textbf{") && latex_b.include?("\\textcolor[HTML]{AA0000}")
    raise "latex flavors did not differ" if latex_a == latex_b

    pdf_a = run(options[:semalume_rs], "pdf", *common_a)
    pdf_b = run(options[:semalume_rs], "pdf", *common_b)
    raise "pdf A invalid header" unless pdf_a.start_with?("%PDF-1.4")
    raise "pdf A missing underline stroke" unless pdf_a.include?(" l S")
    raise "pdf B missing bold font" unless pdf_b.include?("/F2")
    raise "pdf B missing recolor" unless pdf_b.include?("0.667 0.000 0.000 rg")

    docx_xml_a = run(options[:semalume_rs], "docx", *common_a)
    docx_xml_b = run(options[:semalume_rs], "docx", *common_b)
    raise "docx A missing underline run property" unless docx_xml_a.include?("<w:u w:val=\"single\"/>")
    raise "docx B missing bold+color run properties" unless docx_xml_b.include?("<w:b/>") && docx_xml_b.include?("<w:color w:val=\"AA0000\"/>")
    docx_zip = File.join(Dir.tmpdir, "semalume-flavor-validation.docx")
    run(options[:semalume_rs], "docx", *common_a, "--output", docx_zip)
    raise "docx package is not a zip" unless File.binread(docx_zip, 4) == "PK\x03\x04"

    raise "ansi flavors did not differ" if ansi_a == ansi_b
    sample.unlink
    puts "flavor validation ok: underline flavor != bold/color flavor across html+css, ansi, presentation, latex, pdf, docx"
  end
end

ValidateFlavors.main(ARGV) if $PROGRAM_NAME == __FILE__
