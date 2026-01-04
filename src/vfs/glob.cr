module VFS
  # VFS-native glob implementation using only VFS operations.
  # No dependency on Dir.glob.
  module Glob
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
      # Handle absolute vs relative patterns
      if pattern.starts_with?('/')
        glob_recursive(vfs, "/", pattern[1..], match, follow_symlinks)
      else
        # Strip ./ prefix if present
        clean_pattern = pattern.starts_with?("./") ? pattern[2..] : pattern
        glob_recursive(vfs, vfs.current_dir, clean_pattern, match, follow_symlinks)
      end
    end

    private def self.glob_recursive(vfs : FileSystem, base : String, pattern : String,
                                    match : File::MatchOptions,
                                    follow_symlinks : Bool) : Array(String)
      results = [] of String

      # Split pattern into components
      parts = pattern.split('/', remove_empty: false)
      return results if parts.empty?

      first_part = parts[0]
      remaining = parts[1..]?.try(&.join('/'))

      # Handle ** (recursive descent)
      if first_part == "**"
        if remaining.nil? || remaining.empty?
          # ** at end means match everything recursively
          collect_recursive(vfs, base, follow_symlinks).each do |path|
            results << path
          end
        else
          # ** in middle means match at any depth
          [base].each do |dir|
            results.concat(glob_recursive(vfs, dir, remaining, match, follow_symlinks))
          end
          collect_recursive(vfs, base, follow_symlinks).each do |subdir|
            next unless vfs.file.directory?(subdir)
            results.concat(glob_recursive(vfs, subdir, remaining, match, follow_symlinks))
          end
        end
        return results
      end

      # Get entries in current directory
      entries = begin
        vfs.dir.children(base)
      rescue
        return results
      end

      # Match entries against current pattern part
      entries.each do |entry|
        full_path = Path.new(base, entry).to_s

        # Check if entry matches the pattern
        if File.match?(first_part, entry)
          if remaining.nil? || remaining.empty?
            # This is the last component, add to results
            results << full_path
          else
            # More components to match, recurse if this is a directory
            if vfs.file.directory?(full_path)
              results.concat(glob_recursive(vfs, full_path, remaining, match, follow_symlinks))
            end
          end
        end
      end

      results
    end

    private def self.collect_recursive(vfs : FileSystem, base : String, follow_symlinks : Bool) : Array(String)
      results = [base]

      begin
        vfs.dir.children(base).each do |entry|
          full_path = Path.new(base, entry).to_s
          results << full_path
          if vfs.file.directory?(full_path)
            results.concat(collect_recursive(vfs, full_path, follow_symlinks))
          end
        end
      rescue
        # If we can't read the directory, just return what we have
      end

      results
    end
  end
end
