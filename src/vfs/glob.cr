module VFS
  # VFS-native glob implementation using only VFS directory operations.
  #
  # Supports `*`, `?`, character classes, and recursive `**` patterns without
  # touching the host filesystem's `::Dir.glob`.
  #
  # ```
  # vfs = VFS.memory
  # vfs.dir.mkdir_p("/app/src")
  # vfs.file.write("/app/src/main.cr", "")
  # VFS::Glob.glob(vfs, ["/app/**/*.cr"]) # => ["/app/src/main.cr"]
  # ```
  module Glob
    # Maximum recursion depth for `**` expansion.
    MAX_DEPTH = 128

    # Evaluates `patterns` against `vfs` and returns sorted unique matching paths.
    #
    # Relative patterns are evaluated from `vfs.current_dir`. Dotfiles are
    # skipped unless `match` includes `File::MatchOptions::DotFiles` or the
    # pattern segment begins with `.`.
    def self.glob(vfs : FileSystem, patterns : Array(String),
                  match : File::MatchOptions = File::MatchOptions.glob_default,
                  follow_symlinks : Bool = false) : Array(String)
      results = Set(String).new

      patterns.each do |pattern|
        glob_pattern(vfs, pattern, match, follow_symlinks).each do |result|
          results.add(result)
        end
      end

      results.to_a.sort
    end

    private def self.glob_pattern(vfs : FileSystem, pattern : String,
                                  match : File::MatchOptions,
                                  follow_symlinks : Bool) : Array(String)
      if pattern.starts_with?('/')
        base = "/"
        raw_parts = pattern[1..].split('/', remove_empty: true)
      else
        clean_pattern = pattern.starts_with?("./") ? pattern[2..] : pattern
        base = vfs.current_dir
        raw_parts = clean_pattern.split('/', remove_empty: true)
      end

      return [] of String if raw_parts.empty?

      # Collapse consecutive "**" segments to prevent exponential blowup
      parts = [] of String
      raw_parts.each do |part|
        next if part == "**" && parts.last? == "**"
        parts << part
      end

      visited = Set(String).new
      glob_parts(vfs, base, parts, 0, match, follow_symlinks, visited, 0)
    end

    private def self.glob_parts(vfs : FileSystem, base : String, parts : Array(String),
                                index : Int32, match : File::MatchOptions,
                                follow_symlinks : Bool, visited : Set(String),
                                depth : Int32) : Array(String)
      results = [] of String
      return results if index >= parts.size || depth > MAX_DEPTH

      first_part = parts[index]
      has_more = index + 1 < parts.size

      # Handle ** (recursive descent)
      if first_part == "**"
        if !has_more
          # ** at end matches base and all descendants recursively
          collect_recursive(vfs, base, match, follow_symlinks, Set(String).new, depth).each do |path|
            results << path
          end
        else
          # ** in middle matches at zero or more directory depths
          results.concat(glob_parts(vfs, base, parts, index + 1, match, follow_symlinks, visited, depth + 1))

          collect_recursive(vfs, base, match, follow_symlinks, Set(String).new, depth).each do |subdir|
            next if subdir == base
            next unless can_descend_dir?(vfs, subdir, follow_symlinks)
            results.concat(glob_parts(vfs, subdir, parts, index + 1, match, follow_symlinks, visited, depth + 1))
          end
        end
        return results
      end

      entries = begin
        vfs.dir.children(base)
      rescue
        return results
      end

      entries.each do |entry|
        # Respect DotFiles match option: skip dotfiles unless DotFiles is set or pattern starts with '.'
        if entry.starts_with?('.') && !match.dot_files? && !first_part.starts_with?('.')
          next
        end

        full_path = Path.new(base, entry).to_s

        if File.match?(first_part, entry)
          if !has_more
            results << full_path
          elsif can_descend_dir?(vfs, full_path, follow_symlinks)
            canonical = canonical_key(vfs, full_path, follow_symlinks)
            next unless canonical
            next if visited.includes?(canonical)
            visited.add(canonical)
            begin
              results.concat(glob_parts(vfs, full_path, parts, index + 1, match, follow_symlinks, visited, depth + 1))
            ensure
              visited.delete(canonical)
            end
          end
        end
      end

      results
    end

    private def self.collect_recursive(vfs : FileSystem, base : String,
                                       match : File::MatchOptions,
                                       follow_symlinks : Bool,
                                       visited : Set(String),
                                       depth : Int32) : Array(String)
      results = [base]
      return results if depth > MAX_DEPTH

      canonical_base = canonical_key(vfs, base, follow_symlinks)
      return results unless canonical_base
      return results if visited.includes?(canonical_base)
      visited.add(canonical_base)

      begin
        vfs.dir.children(base).each do |entry|
          next if entry.starts_with?('.') && !match.dot_files?

          full_path = Path.new(base, entry).to_s
          results << full_path

          if can_descend_dir?(vfs, full_path, follow_symlinks)
            results.concat(collect_recursive(vfs, full_path, match, follow_symlinks, visited, depth + 1))
          end
        end
      rescue
        # If we can't read the directory, return what we have
      ensure
        visited.delete(canonical_base)
      end

      results
    end

    private def self.can_descend_dir?(vfs : FileSystem, path : String, follow_symlinks : Bool) : Bool
      if !follow_symlinks && vfs.file.symlink?(path)
        return false
      end
      vfs.file.directory?(path)
    rescue
      false
    end

    private def self.canonical_key(vfs : FileSystem, path : String, follow_symlinks : Bool) : String?
      if follow_symlinks
        vfs.file.realpath(path)
      else
        Path.new(path).normalize.to_s
      end
    rescue
      # Symlink loop or broken symlink
      nil
    end
  end
end
