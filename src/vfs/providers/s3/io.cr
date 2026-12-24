# :nodoc:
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
      response = @client.head_object(@key)
      raise File::NotFoundError.new("Not found", file: @key) if response.status_code == 404
      unless (200..299).includes?(response.status_code)
        raise IO::Error.new("S3 HEAD failed (#{response.status_code}): #{@client.extract_s3_error(response)}")
      end
      @size = response.headers["Content-Length"].to_i64
      self.buffer_size = buffer_size
    end

    def unbuffered_read(slice : Bytes) : Int32
      raise IO::Error.new("Closed stream") if @closed
      return 0 if @pos >= @size || slice.empty?

      end_pos = Math.min(@pos + slice.size - 1, @size - 1)
      response = @client.get_object_range(@key, @pos, end_pos)
      unless response.status_code == 200 || response.status_code == 206
        raise IO::Error.new("S3 Range GET failed (#{response.status_code}): #{@client.extract_s3_error(response)}")
      end

      body = response.body
      bytes_to_copy = Math.min(slice.size, body.bytesize)
      slice.copy_from(body.to_slice[0, bytes_to_copy])
      @pos += bytes_to_copy
      bytes_to_copy
    end

    def unbuffered_write(slice : Bytes) : Nil
      raise IO::Error.new("ReadOnlyIO is read-only")
    end

    def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Nil
      new_pos = case whence
                when .set?     then offset.to_i64
                when .current? then @pos - @in_buffer_rem.size + offset.to_i64
                when .end?     then @size + offset.to_i64
                else                @pos
                end
      new_pos = new_pos.clamp(0_i64, @size)

      buffered_start = @pos - @in_buffer_rem.size
      if new_pos < buffered_start || new_pos > @pos
        @in_buffer_rem = Bytes.empty
        @pos = new_pos
      else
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

      @upload_id ||= @client.initiate_multipart(@key)

      upload_id = @upload_id || raise "Upload ID not initialized"
      begin
        etag = @client.upload_part(@key, upload_id, @part_number, IO::Memory.new(slice))
        @parts << {part_number: @part_number, etag: etag}
        @part_number += 1
      rescue ex
        @client.abort_multipart(@key, upload_id) rescue nil
        @upload_id = nil
        raise ex
      end
    end

    def unbuffered_read(slice : Bytes) : Int32
      raise IO::Error.new("WriteOnlyIO is write-only")
    end

    def unbuffered_flush : Nil
    end

    def unbuffered_close : Nil
      return if @closed
      @closed = true

      if upload_id = @upload_id
        begin
          if @out_count > 0
            etag = @client.upload_part(@key, upload_id, @part_number,
              IO::Memory.new(Slice.new(@out_buffer, @out_count)))
            @parts << {part_number: @part_number, etag: etag}
          end
          @client.complete_multipart(@key, upload_id, @parts)
        rescue ex
          @client.abort_multipart(@key, upload_id) rescue nil
          raise ex
        ensure
          @upload_id = nil
        end
      elsif @out_count > 0
        response = @client.put_object(@key, IO::Memory.new(Slice.new(@out_buffer, @out_count)))
        unless (200..299).includes?(response.status_code)
          raise IO::Error.new("S3 PUT failed (#{response.status_code}): #{@client.extract_s3_error(response)}")
        end
      else
        response = @client.put_object(@key, IO::Memory.new)
        unless (200..299).includes?(response.status_code)
          raise IO::Error.new("S3 PUT failed (#{response.status_code}): #{@client.extract_s3_error(response)}")
        end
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

      return if existing_size > 0 && new_data.size == 0

      if existing_size == 0
        upload_new_file(new_data)
      elsif existing_size < PART_SIZE
        upload_small_file_append(existing_size, new_data)
      else
        upload_large_file_append(existing_size, new_data)
      end
    end

    private def upload_new_file(new_data : Bytes) : Nil
      response = if new_data.size > 0
                   @client.put_object(@key, IO::Memory.new(new_data))
                 else
                   @client.put_object(@key, IO::Memory.new)
                 end
      unless (200..299).includes?(response.status_code)
        raise IO::Error.new("S3 PUT failed (#{response.status_code}): #{@client.extract_s3_error(response)}")
      end
    end

    private def upload_small_file_append(existing_size : Int64, new_data : Bytes) : Nil
      response = @client.get_object(@key)
      unless (200..299).includes?(response.status_code)
        raise IO::Error.new("S3 GET failed (#{response.status_code}): #{@client.extract_s3_error(response)}")
      end
      existing_data = response.body.to_slice
      combined = Bytes.new(existing_data.size + new_data.size)
      combined.copy_from(existing_data)
      combined[existing_data.size, new_data.size].copy_from(new_data)
      put_resp = @client.put_object(@key, IO::Memory.new(combined))
      unless (200..299).includes?(put_resp.status_code)
        raise IO::Error.new("S3 PUT failed (#{put_resp.status_code}): #{@client.extract_s3_error(put_resp)}")
      end
    end

    private def upload_large_file_append(existing_size : Int64, new_data : Bytes) : Nil
      upload_id = @client.initiate_multipart(@key)
      parts = [] of NamedTuple(part_number: Int32, etag: String)

      begin
        etag = @client.upload_part_copy(@key, upload_id, 1, @key, 0, existing_size - 1)
        parts << {part_number: 1, etag: etag}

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
  # ============================================
  class ReadWriteIO < IO
    include IO::Buffered

    READ_BUFFER_SIZE = 64 * 1024

    @client : Client
    @key : String
    @mode : String
    @committed_size : Int64 = 0
    @read_pos : Int64 = 0
    @write_buffer_start : Int64 = 0
    @closed : Bool = false

    def initialize(@client, @key, @mode)
      self.buffer_size = PART_SIZE

      @committed_size = 0_i64
      @write_buffer_start = 0_i64

      case @mode
      when "r+", "r+b", "rb+"
        size = @client.get_object_size(@key)
        raise File::NotFoundError.new("Not found", file: @key) unless size
        @committed_size = size
        @write_buffer_start = size
      when "w+", "w+b", "wb+"
        @client.delete_object(@key) rescue nil
      when "a+", "a+b", "ab+"
        @committed_size = @client.get_object_size(@key) || 0_i64
        @write_buffer_start = @committed_size
      else
        raise ArgumentError.new("Unknown mode: #{@mode}")
      end
    end

    def unbuffered_read(slice : Bytes) : Int32
      raise IO::Error.new("Closed stream") if @closed
      return 0 if slice.empty?

      total_size = @committed_size + @out_count
      return 0 if @read_pos >= total_size

      bytes_to_read = Math.min(slice.size.to_i64, total_size - @read_pos).to_i32

      if @read_pos < @committed_size
        committed_bytes = Math.min(bytes_to_read.to_i64, @committed_size - @read_pos).to_i32
        end_pos = @read_pos + committed_bytes - 1
        response = @client.get_object_range(@key, @read_pos, end_pos)
        unless response.status_code == 200 || response.status_code == 206
          raise IO::Error.new("S3 Range GET failed (#{response.status_code}): #{@client.extract_s3_error(response)}")
        end
        body = response.body
        actual_read = Math.min(committed_bytes, body.bytesize)
        slice[0, actual_read].copy_from(body.to_slice[0, actual_read])
        @read_pos += actual_read

        if actual_read == committed_bytes && bytes_to_read > committed_bytes
          buffer_bytes = bytes_to_read - committed_bytes
          slice[committed_bytes, buffer_bytes].copy_from(@out_buffer, buffer_bytes)
          @read_pos += buffer_bytes
          return committed_bytes + buffer_bytes
        end
        actual_read
      else
        buffer_offset = (@read_pos - @committed_size).to_i32
        available = @out_count - buffer_offset
        to_copy = Math.min(bytes_to_read, available)
        slice[0, to_copy].copy_from(@out_buffer + buffer_offset, to_copy)
        @read_pos += to_copy
        to_copy
      end
    end

    def unbuffered_write(slice : Bytes) : Nil
      raise IO::Error.new("Closed stream") if @closed
      return if slice.empty?

      if @committed_size == 0
        response = @client.put_object(@key, IO::Memory.new(slice))
        unless (200..299).includes?(response.status_code)
          raise IO::Error.new("S3 PUT failed (#{response.status_code}): #{@client.extract_s3_error(response)}")
        end
        @committed_size = slice.size.to_i64
        @write_buffer_start = @committed_size
      elsif @committed_size < PART_SIZE
        response = @client.get_object(@key)
        unless (200..299).includes?(response.status_code)
          raise IO::Error.new("S3 GET failed (#{response.status_code}): #{@client.extract_s3_error(response)}")
        end
        existing_data = response.body.to_slice
        combined = Bytes.new(existing_data.size + slice.size)
        combined.copy_from(existing_data)
        combined[existing_data.size, slice.size].copy_from(slice)
        put_resp = @client.put_object(@key, IO::Memory.new(combined))
        unless (200..299).includes?(put_resp.status_code)
          raise IO::Error.new("S3 PUT failed (#{put_resp.status_code}): #{@client.extract_s3_error(put_resp)}")
        end
        @committed_size = (existing_data.size + slice.size).to_i64
        @write_buffer_start = @committed_size
      else
        upload_id = @client.initiate_multipart(@key)
        parts = [] of NamedTuple(part_number: Int32, etag: String)
        part_num = 1

        begin
          etag = @client.upload_part_copy(@key, upload_id, part_num, @key, 0, @committed_size - 1)
          parts << {part_number: part_num, etag: etag}
          part_num += 1

          etag = @client.upload_part(@key, upload_id, part_num, IO::Memory.new(slice))
          parts << {part_number: part_num, etag: etag}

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
    end

    def unbuffered_close : Nil
      return if @closed
      @closed = true
    end

    def unbuffered_rewind : Nil
      @read_pos = 0
    end

    def closed? : Bool
      @closed
    end
  end
end
