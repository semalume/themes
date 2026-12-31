#!/usr/bin/env ruby
# frozen_string_literal: true

# Builds (or checks) mapping/bridge.json: the versioned bidirectional
# role <-> ecosystem mapping table for the theme bridge. The shared TSV
# tables in the grammars repository remain the single source of truth;
# this manifest records their content checksum, mapping version and the
# derived reverse (role -> scope/token) index used by exports.
#
#   ruby tools/build_bridge_mapping.rb --grammars ../grammars
#   ruby tools/build_bridge_mapping.rb --grammars ../grammars --check
#   ruby tools/build_bridge_mapping.rb --grammars ../grammars --version 1.1.0

require "date"
require "json"
require "optparse"
require_relative "lib/theme_bridge"

module BuildBridgeMapping
  ROOT = File.expand_path("..", __dir__)
  DEFAULT_OUT = File.join(ROOT, "mapping", "bridge.json")

  module_function

  def main(argv)
    options = {
      grammars: ThemeImport.grammars_root,
      out: DEFAULT_OUT,
      version: nil,
      updated_at: nil,
      check: false,
    }
    OptionParser.new do |parser|
      parser.on("--grammars DIR", "Grammars checkout root") { |value| options[:grammars] = value }
      parser.on("--out PATH", "Bridge mapping manifest path") { |value| options[:out] = value }
      parser.on("--version VERSION", "Mapping version (default: keep existing or 1.0.0)") { |value| options[:version] = value }
      parser.on("--updated-at DATE", "Manifest date (default: keep existing or today)") { |value| options[:updated_at] = value }
      parser.on("--check", "Fail if the manifest differs from the generated one") { options[:check] = true }
      parser.on("--vocabulary PATH", "semalume-vocabulary.json") { |value| options[:vocabulary] = value }
    end.parse!(argv)

    vocabulary_path = options[:vocabulary] || File.join(options[:grammars], "vocabulary", "semalume-vocabulary.json")
    existing_version = nil
    existing_updated_at = nil
    if File.file?(options[:out])
      existing = JSON.parse(File.read(options[:out]))
      existing_version = existing["mapping_version"]
      existing_updated_at = existing["updated_at"]
    end
    version = options[:version] || existing_version || "1.0.0"
    updated_at = options[:updated_at] || existing_updated_at || Date.today.iso8601

    manifest = ThemeBridge.build_manifest(
      grammars_root: options[:grammars],
      vocabulary_path: vocabulary_path,
      mapping_version: version,
      updated_at: updated_at
    )
    content = "#{JSON.pretty_generate(manifest)}\n"
    if options[:check]
      current = File.file?(options[:out]) ? File.read(options[:out]) : nil
      if current == content
        puts "bridge mapping manifest ok (version #{version})"
        return 0
      end
      warn "bridge mapping manifest is stale: regenerate with tools/build_bridge_mapping.rb"
      return 1
    end
    File.write(options[:out], content)
    puts "wrote #{options[:out]} (mapping_version #{version})"
    0
  end
end

exit(BuildBridgeMapping.main(ARGV)) if $PROGRAM_NAME == __FILE__
