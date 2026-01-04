module VFS::S3
  PART_SIZE = 5 * 1024 * 1024 # 5MB - S3 minimum part size

  # ============================================
  # Read-only IO (r, rb) - Full seek support via Range GET
  # Uses IO::Buffered to batch Range requests for efficiency
  # ============================================
  class ReadOnlyIO < IO
    include IO::Buffered

    @client : Client
    @key : String
    @pos : Int64 = 0
    @size : Int64
    @closed : Bool = false

    def initialize(@client, @key, buffer_size : Int32 = 256 * 1024)
      # HEAD to get file size
      response = @client.head_object(@key)
      raise File::NotFoundError.new("Not found", file: @key) if response.status_code == 404
      @size = response.headers["Content-Length"].to_i64
      self.buffer_size = buffer_size
    end

    # Called by IO::Buffered to fill read buffer
    def unbuffered_read(slice : Bytes) : Int32
      raise IO::Error.new("Closed stream") if @closed
      return 0 if @pos >= @size || slice.empty?

      # Range GET - request up to slice.size bytes
      end_pos = Math.min(@pos + slice.size - 1, @size - 1)
      response = @client.get_object_range(@key, @pos, end_pos)

      # Read from response body
      body = response.body
      bytes_to_copy = Math.min(slice.size, body.bytesize)
      slice.copy_from(body.to_slice[0, bytes_to_copy])
      @pos += bytes_to_copy
      bytes_to_copy
    end

    def unbuffered_write(slice : Bytes) : Nil
      raise IO::Error.new("ReadOnlyIO is read-only")
    end

    # Seek support - invalidates buffer on non-sequential seek
    def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Nil
      new_pos = case whence
                when .set?     then offset.to_i64
                when .current? then @pos - @in_buffer_rem.size + offset.to_i64
                when .end?     then @size + offset.to_i64
                else                @pos
                end
      new_pos = new_pos.clamp(0_i64, @size)

      # If seeking outside buffered region, invalidate buffer
      buffered_start = @pos - @in_buffer_rem.size
      if new_pos < buffered_start || new_pos > @pos
        @in_buffer_rem = Bytes.empty
        @pos = new_pos
      else
        # Seek within buffer - just adjust remainder
        skip_bytes = (new_pos - buffered_start).to_i32
        @in_buffer_rem = Slice.new(@in_buffer + skip_bytes, (@pos - new_pos).to_i32)
      end
    end

    def pos : Int64
      @pos - @in_buffer_rem.size
    end

    def unbuffered_flush : Nil
    end

    def unbuffered_close : Nil
      @closed = true
    end

    def unbuffered_rewind : Nil
      @pos = 0
      @in_buffer_rem = Bytes.empty
    end

    def closed? : Bool
      @closed
    end
  end

  # ============================================
  # Write-only IO (w, wb) - Streaming multipart upload
  # ============================================
  class WriteOnlyIO < IO
    include IO::Buffered

    @client : Client
    @key : String
    @upload_id : String?
    @parts : Array(NamedTuple(part_number: Int32, etag: String))
    @part_number : Int32 = 1
    @total_written : Int64 = 0
    @closed : Bool = false

    def initialize(@client, @key)
      @parts = [] of NamedTuple(part_number: Int32, etag: String)
      self.buffer_size = PART_SIZE
    end

    def unbuffered_write(slice : Bytes) : Nil
      raise IO::Error.new("Closed stream") if @closed
      return if slice.empty?
      @total_written += slice.size

      # Start multipart on first real write
      @upload_id ||= @client.initiate_multipart(@key)

      # Upload this chunk as a part
      upload_id = @upload_id || raise "Upload ID not initialized"
      etag = @client.upload_part(@key, upload_id, @part_number, IO::Memory.new(slice))
      @parts << {part_number: @part_number, etag: etag}
      @part_number += 1
    end

    def unbuffered_read(slice : Bytes) : Int32
      raise IO::Error.new("WriteOnlyIO is write-only")
    end

    def unbuffered_flush : Nil
      # Handled by IO::Buffered
    end

    def unbuffered_close : Nil
      return if @closed
      @closed = true

      if upload_id = @upload_id
        # If multipart was started, upload any remaining buffered data as final part
        if @out_count > 0
          etag = @client.upload_part(@key, upload_id, @part_number,
            IO::Memory.new(Slice.new(@out_buffer, @out_count)))
          @parts << {part_number: @part_number, etag: etag}
        end
        @client.complete_multipart(@key, upload_id, @parts)
      elsif @out_count > 0
        # Small file - simple PUT
        @client.put_object(@key, IO::Memory.new(Slice.new(@out_buffer, @out_count)))
      else
        # Empty file
        @client.put_object(@key, IO::Memory.new)
      end
    end

    def unbuffered_rewind : Nil
      raise IO::Error.new("Cannot rewind WriteOnlyIO")
    end

    def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Nil
      raise IO::Error.new("Cannot seek on write-only stream")
    end

    def pos : Int64
      @total_written
    end

    def closed? : Bool
      @closed
    end
  end

  # ============================================
  # Append-only IO (a, ab) - Smart multipart vs simple PUT
  # Uses multipart with UploadPartCopy for large appends (no download)
  # Uses simple PUT for small appends (downloads existing only if needed)
  # ============================================
  class AppendOnlyIO < IO
    @client : Client
    @key : String
    @new_content : IO::Memory
    @closed : Bool = false

    def initialize(@client, @key)
      @new_content = IO::Memory.new
    end

    def read(slice : Bytes) : Int32
      raise IO::Error.new("AppendOnlyIO is write-only")
    end

    def write(slice : Bytes) : Nil
      raise IO::Error.new("Closed stream") if @closed
      @new_content.write(slice)
    end

    def flush : Nil
      @new_content.flush
    end

    def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Nil
      raise IO::Error.new("Cannot seek on append-only stream")
    end

    def pos : Int64
      @new_content.pos.to_i64
    end

    def close : Nil
      return if @closed
      @closed = true

      new_data = @new_content.to_slice
      existing_size = @client.get_object_size(@key) || 0_i64

      # If there's existing data but nothing new, we're done - don't re-upload
      return if existing_size > 0 && new_data.size == 0

      # Choose upload strategy based on existing file size
      if existing_size == 0
        upload_new_file(new_data)
      elsif existing_size < PART_SIZE
        upload_small_file_append(existing_size, new_data)
      else
        upload_large_file_append(existing_size, new_data)
      end
    end

    # Upload when no existing file exists
    private def upload_new_file(new_data : Bytes) : Nil
      if new_data.size > 0
        @client.put_object(@key, IO::Memory.new(new_data))
      else
        @client.put_object(@key, IO::Memory.new)
      end
    end

    # Append to small existing file (< 5MB) - download and combine
    private def upload_small_file_append(existing_size : Int64, new_data : Bytes) : Nil
      response = @client.get_object(@key)
      existing_data = response.body.to_slice
      combined = Bytes.new(existing_data.size + new_data.size)
      combined.copy_from(existing_data)
      combined[existing_data.size, new_data.size].copy_from(new_data)
      @client.put_object(@key, IO::Memory.new(combined))
    end

    # Append to large existing file (>= 5MB) - use multipart with server-side copy
    private def upload_large_file_append(existing_size : Int64, new_data : Bytes) : Nil
      upload_id = @client.initiate_multipart(@key)
      parts = [] of NamedTuple(part_number: Int32, etag: String)

      begin
        # Part 1: Copy existing data server-side (no download)
        etag = @client.upload_part_copy(@key, upload_id, 1, @key, 0, existing_size - 1)
        parts << {part_number: 1, etag: etag}

        # Part 2: Upload new data (last part, can be any size)
        if new_data.size > 0
          etag = @client.upload_part(@key, upload_id, 2, IO::Memory.new(new_data))
          parts << {part_number: 2, etag: etag}
        end

        @client.complete_multipart(@key, upload_id, parts)
      rescue ex
        @client.abort_multipart(@key, upload_id) rescue nil
        raise ex
      end
    end

    def closed? : Bool
      @closed
    end
  end

  # ============================================
  # Read-Write IO (r+, w+, a+) - Incremental commit mode
  #
  # Uses incremental commits to enable full read-write semantics:
  # - Each buffer flush completes the upload immediately
  # - Next write starts new upload, copying existing data server-side
  # - Reads work for both committed data (Range GET) and buffer (in-memory)
  #
  # TRADE-OFF: More S3 API calls per write, but full read-write works.
  # Document this to discourage casual use - most users should use
  # unidirectional modes (r, w, a) for better performance.
  # ============================================
  class ReadWriteIO < IO
    include IO::Buffered

    READ_BUFFER_SIZE = 64 * 1024 # 64KB for read buffering

    @client : Client
    @key : String
    @mode : String
    @committed_size : Int64 = 0 # Size of data committed to S3
    @read_pos : Int64 = 0
    @write_buffer_start : Int64 = 0 # Position where write buffer begins
    @closed : Bool = false

    def initialize(@client, @key, @mode)
      self.buffer_size = PART_SIZE

      # Initialize with defaults
      @committed_size = 0_i64
      @write_buffer_start = 0_i64

      case @mode
      when "r+", "r+b", "rb+"
        # File must exist
        size = @client.get_object_size(@key)
        raise File::NotFoundError.new("Not found", file: @key) unless size
        @committed_size = size
        @write_buffer_start = size
      when "w+", "w+b", "wb+"
        # Truncate - start fresh, delete if exists
        @client.delete_object(@key) rescue nil
        # Use defaults: 0, 0
      when "a+", "a+b", "ab+"
        # Append mode - preserve existing
        @committed_size = @client.get_object_size(@key) || 0_i64
        @write_buffer_start = @committed_size
      else
        raise ArgumentError.new("Unknown mode: #{@mode}")
      end
    end

    # Read from committed data (Range GET) or write buffer (in-memory)
    def unbuffered_read(slice : Bytes) : Int32
      raise IO::Error.new("Closed stream") if @closed
      return 0 if slice.empty?

      total_size = @committed_size + @out_count
      return 0 if @read_pos >= total_size

      bytes_to_read = Math.min(slice.size.to_i64, total_size - @read_pos).to_i32

      if @read_pos < @committed_size
        # Reading from committed data - use Range GET
        committed_bytes = Math.min(bytes_to_read.to_i64, @committed_size - @read_pos).to_i32
        end_pos = @read_pos + committed_bytes - 1
        response = @client.get_object_range(@key, @read_pos, end_pos)
        body = response.body
        actual_read = Math.min(committed_bytes, body.bytesize)
        slice[0, actual_read].copy_from(body.to_slice[0, actual_read])
        @read_pos += actual_read

        # If we need more bytes from the buffer
        if actual_read == committed_bytes && bytes_to_read > committed_bytes
          buffer_bytes = bytes_to_read - committed_bytes
          buffer_offset = 0 # We're at the start of the buffer
          slice[committed_bytes, buffer_bytes].copy_from(@out_buffer + buffer_offset, buffer_bytes)
          @read_pos += buffer_bytes
          return committed_bytes + buffer_bytes
        end
        actual_read
      else
        # Reading from write buffer only
        buffer_offset = (@read_pos - @committed_size).to_i32
        available = @out_count - buffer_offset
        to_copy = Math.min(bytes_to_read, available)
        slice[0, to_copy].copy_from(@out_buffer + buffer_offset, to_copy)
        @read_pos += to_copy
        to_copy
      end
    end

    # On buffer flush: commit immediately so reads can access the data
    def unbuffered_write(slice : Bytes) : Nil
      raise IO::Error.new("Closed stream") if @closed
      return if slice.empty?

      # Incremental commit strategy - but must respect S3 part size constraints:
      # All parts except the last must be >= PART_SIZE

      if @committed_size == 0
        # No committed data - simple PUT
        @client.put_object(@key, IO::Memory.new(slice))
        @committed_size = slice.size.to_i64
        @write_buffer_start = @committed_size
      elsif @committed_size < PART_SIZE
        # Committed data too small for multipart - download, combine, and PUT
        response = @client.get_object(@key)
        existing_data = response.body.to_slice
        combined = Bytes.new(existing_data.size + slice.size)
        combined.copy_from(existing_data)
        combined[existing_data.size, slice.size].copy_from(slice)
        @client.put_object(@key, IO::Memory.new(combined))
        @committed_size = (existing_data.size + slice.size).to_i64
        @write_buffer_start = @committed_size
      else
        # Committed data >= PART_SIZE - use multipart with server-side copy
        upload_id = @client.initiate_multipart(@key)
        parts = [] of NamedTuple(part_number: Int32, etag: String)
        part_num = 1

        begin
          # Copy existing committed data as part 1 (server-side, valid part >= PART_SIZE)
          etag = @client.upload_part_copy(@key, upload_id, part_num, @key, 0, @committed_size - 1)
          parts << {part_number: part_num, etag: etag}
          part_num += 1

          # Upload new data as part 2 (last part, can be any size)
          etag = @client.upload_part(@key, upload_id, part_num, IO::Memory.new(slice))
          parts << {part_number: part_num, etag: etag}

          # Complete immediately - data is now readable
          @client.complete_multipart(@key, upload_id, parts)
          @committed_size += slice.size
          @write_buffer_start = @committed_size
        rescue ex
          @client.abort_multipart(@key, upload_id) rescue nil
          raise ex
        end
      end
    end

    def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Nil
      total_size = @committed_size + @out_count
      new_pos = case whence
                when .set?     then offset.to_i64
                when .current? then @read_pos + offset.to_i64
                when .end?     then total_size + offset.to_i64
                else                @read_pos
                end
      @read_pos = new_pos.clamp(0_i64, total_size)
    end

    def pos : Int64
      @read_pos
    end

    def unbuffered_flush : Nil
      # Flush is handled by unbuffered_write
    end

    def unbuffered_close : Nil
      return if @closed
      @closed = true
      # Any remaining buffer data is committed via IO::Buffered calling unbuffered_write
    end

    def unbuffered_rewind : Nil
      @read_pos = 0
    end

    def closed? : Bool
      @closed
    end
  end
end
