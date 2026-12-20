# frozen_string_literal: true

module Infra
  # A wrangler.toml as text, read and changed line by line so that comments and the order stay as they are. It knows tables `[a.b]`, arrays of tables
  # `[[a.b]]` and `key = "string"`; it is not a TOML parser, it handles what the wrangler files of these repositories hold.
  class Toml
    Section = Struct.new(:header, :array, :lines)

    HEADER = /\A\s*(\[\[?)([^\]]+)\]\]?\s*(#.*)?\z/

    attr_reader :sections

    def initialize(text)
      @sections = [Section.new("", false, [])]
      text.each_line do |line|
        if (m = line.chomp.match(HEADER))
          @sections << Section.new(m[2].strip, m[1] == "[[", [line])
        else
          @sections.last.lines << line
        end
      end
    end

    def to_s = @sections.flat_map(&:lines).join

    # The sections of a table (`array: false`) or the entries of an array of tables, those with `where = [key, value]` if given.
    def entries(table, array: false, where: nil)
      found = @sections.select { |s| s.header == table && s.array == array }
      found = found.select { |s| value(s, where[0]) == where[1] } if where
      found
    end

    def value(section, key)
      section.lines.each do |line|
        m = line.match(/\A\s*#{Regexp.escape(key)}\s*=\s*"((?:[^"\\]|\\.)*)"/)
        return m[1] if m
      end
      nil
    end

    # Sets the value of `key` in the section: replaces it (a comment after it stays), or adds a line after the last line that has content.
    def set(section, key, value)
      pattern = /\A(\s*#{Regexp.escape(key)}\s*=\s*)"(?:[^"\\]|\\.)*"/
      index = section.lines.index { |line| line.match?(pattern) }
      if index
        section.lines[index] = section.lines[index].sub(pattern) { "#{Regexp.last_match(1)}\"#{value}\"" }
      else
        last = section.lines.rindex { |line| !line.strip.empty? } || -1
        section.lines[last] = "#{section.lines[last].chomp}\n" if last >= 0
        section.lines.insert(last + 1, %(#{key} = "#{value}"\n))
      end
    end

    # A new table or array entry at the end of the file.
    def append(header, array, pairs)
      @sections.last.lines << "\n" unless @sections.last.lines.empty? || @sections.last.lines.last.strip.empty?
      lines = [array ? "[[#{header}]]\n" : "[#{header}]\n"] + pairs.map { |k, v| %(#{k} = "#{v}"\n) }
      @sections << Section.new(header, array, lines)
    end
  end
end
