# frozen_string_literal: true

module Infra
  # Compares the files that carry names with what infra.yaml demands. Every difference is a Finding: the file, what it should say (a line or block to
  # copy) and what it says. Generate writes the fix for the ones that can be written.
  class Check
    Finding = Struct.new(:file, :expected, :found, keyword_init: true)

    attr_reader :findings, :checked

    def initialize(config, root, requirements: nil)
      @config = config
      @root = root
      @requirements = requirements || Requirements.new(config).all
      @findings = []
      @checked = 0
    end

    def run
      @requirements.group_by(&:file).each do |file, requirements|
        path = File.join(@root, file)
        unless File.exist?(path)
          @findings << Finding.new(file: file, expected: "the file", found: "does not exist")
          next
        end
        text = File.read(path)
        toml = Toml.new(text)
        requirements.each { |requirement| requirement.is_a?(Text) ? text_requirement(file, text, requirement) : requirement(file, toml, requirement) }
      end
      self
    end

    private

    def text_requirement(file, text, requirement)
      @checked += 1
      return if text.include?(requirement.must_contain)

      @findings << Finding.new(file: file, expected: requirement.line, found: "#{requirement.must_contain} is not in the file")
    end

    def requirement(file, toml, req)
      @checked += 1
      entries = toml.entries(req.table, array: req.list, where: req.where)
      if entries.empty?
        return if req.optional

        found = req.where ? %(no [[#{req.table}]] with #{req.where[0]} = "#{req.where[1]}") : "no #{req.list ? "[[#{req.table}]]" : "[#{req.table}]"}"
        return @findings << Finding.new(file: file, expected: req.table.empty? ? req.line : req.block, found: found)
      end
      entries.each do |section|
        found = toml.value(section, req.key)
        next if found == req.value

        @findings << Finding.new(file: file, expected: req.line, found: found.nil? ? "#{req.key} is not set in [#{req.table}]" : %(#{req.key} = "#{found}"))
      end
    end
  end
end
