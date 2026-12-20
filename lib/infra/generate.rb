# frozen_string_literal: true

module Infra
  # Writes what Check finds wrong: replaces a wrong value, adds a missing key to its table, adds a missing array entry that is named by a key (a
  # binding). What it cannot know (a missing file, a missing table, a name in a workflow) it hands back as `manual`, with the line to write.
  class Generate
    Result = Struct.new(:changed, :manual, keyword_init: true)

    def initialize(config, root, requirements: nil, write: true)
      @root = root
      @write = write
      @requirements = requirements || Requirements.new(config).all
    end

    def run
      changed = []
      manual = []
      @requirements.group_by(&:file).each do |file, requirements|
        path = File.join(@root, file)
        unless File.exist?(path)
          manual << Check::Finding.new(file: file, expected: "the file", found: "does not exist")
          next
        end
        original = File.read(path)
        toml = Toml.new(original)
        requirements.each do |requirement|
          if requirement.is_a?(Text)
            next if original.include?(requirement.must_contain)

            manual << Check::Finding.new(file: file, expected: requirement.line, found: "#{requirement.must_contain} is not in the file")
          else
            fix(file, toml, requirement, manual)
          end
        end
        next if toml.to_s == original

        File.write(path, toml.to_s) if @write
        changed << file
      end
      Result.new(changed: changed, manual: manual)
    end

    private

    def fix(file, toml, req, manual)
      entries = toml.entries(req.table, array: req.list, where: req.where)
      if entries.empty?
        return if req.optional

        if req.where
          toml.append(req.table, true, [req.where, [req.key, req.value]])
        else
          found = "no #{req.list ? "[[#{req.table}]]" : "[#{req.table}]"}"
          manual << Check::Finding.new(file: file, expected: req.table.empty? ? req.line : req.block, found: found)
        end
        return
      end
      entries.each { |section| toml.set(section, req.key, req.value) unless toml.value(section, req.key) == req.value }
    end
  end
end
