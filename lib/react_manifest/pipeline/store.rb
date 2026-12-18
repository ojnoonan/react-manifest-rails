require "digest"
require "fileutils"
require "securerandom"
require "zlib"

module ReactManifest
  module Pipeline
    # Digest-keyed on-disk cache (tmp/cache/react_manifest) that survives restarts, with an
    # in-process layer in front. Entries are immutable, so nothing ever invalidates them.
    #   file.pack                    every transformed source file, one append-only file
    #   bundle/<name>-<digest>.js    one concatenated bundle
    #
    # The pack is a sequence of records: "RMP1", value size (u32), crc32 of the value (u32), 32-byte key, value.
    # Writers append under flock, so concurrent Puma workers and a rake task interleave whole records only. A reader
    # skips a record whose crc fails but whose length fits (bit rot loses only that record, which is rebuilt on its
    # next use) and stops at the first bad magic or a length past the end: a crash mid-append leaves a torn tail that
    # is never served, and the next writer truncates it away before appending. Every refresh first re-reads the last
    # record header it knew; if the bytes there changed, another process wiped and rebuilt the pack, the in-memory
    # view is dropped, and this process never truncates a pack it has not just re-verified under the lock.
    class Store
      MEMORY_LIMIT = 4000
      PACK_LIMIT = 128 * 1024 * 1024 # a cache: past this it is dropped and rebuilt, nothing is lost
      MAGIC = "RMP1".b.freeze
      HEADER = 4 + 4 + 4 + 32
      BATCH = :react_manifest_store_batch
      BUNDLE_LIMIT = 500 # bundle files kept; the oldest go first (each development edit that moves a chunk adds one)

      attr_reader :dir

      def initialize(dir)
        @dir = dir.to_s
        @memory = {}
        @mutex = Mutex.new
        @pack_data = "".b
        @pack_index = {}
      end

      # key parts identify the content: file digest, Transform backend id, options.
      def fetch_file(*key_parts)
        key = Digest::SHA256.hexdigest(key_parts.join("\0"))[0, 32]
        cached = @mutex.synchronize { @memory["f:#{key}"] } || pack_read(key)
        return remember("f:#{key}", cached) if cached

        content = yield
        remember("f:#{key}", content)
        (batch = Thread.current[BATCH]) ? batch[key] = content : pack_write(key => content)
        content
      end

      # Appends the files transformed inside the block as one write. Per thread: another request's thread never
      # writes into, or ends, this one's batch.
      def batch
        return yield if Thread.current[BATCH]

        pending = Thread.current[BATCH] = {}
        begin
          yield
        ensure
          Thread.current[BATCH] = nil
          pack_write(pending) unless pending.empty?
        end
      end

      def fetch_bundle(name, digest, &block)
        rel = File.join("bundle", "#{name}-#{digest}.js")
        cached = @mutex.synchronize { @memory[rel] } || read(rel)
        return remember(rel, cached) if cached

        remember(rel, block.call.tap { |content| write(rel, content) })
      end

      # nil when the bundle was never built (or the cache dir was wiped).
      def read_bundle(name, digest)
        read(File.join("bundle", "#{name}-#{digest}.js"))
      end

      private

      def remember(rel, content)
        @mutex.synchronize do
          @memory.clear if @memory.size >= MEMORY_LIMIT # dev edits mint new keys forever
          @memory[rel] = content
        end
      end

      def read(rel)
        File.read(File.join(@dir, rel), encoding: "utf-8")
      rescue SystemCallError
        nil
      end

      # Atomic: a concurrent reader sees the old file or the whole new one. A cache that cannot be written (read-only
      # tmp) is skipped: the in-process layer still serves.
      def write(rel, content)
        path = File.join(@dir, rel)
        FileUtils.mkdir_p(File.dirname(path))
        tmp = "#{path}.#{Process.pid}.#{SecureRandom.hex(4)}.tmp"
        File.write(tmp, content)
        File.rename(tmp, path)
        prune(File.dirname(path))
      rescue SystemCallError
        nil
      end

      def prune(dir)
        files = Dir.children(dir)
        return if files.size <= BUNDLE_LIMIT

        files.map { |f| File.join(dir, f) }.sort_by { |f| File.mtime(f) }.first(files.size - BUNDLE_LIMIT).each do |f|
          File.delete(f)
        end
      end

      # --- pack ---------------------------------------------------------------------------------------------

      def pack_path = File.join(@dir, "file.pack")

      def pack_read(key)
        @mutex.synchronize do
          pack_refresh unless @pack_index.key?(key)
          offset, size = @pack_index[key]
          offset && @pack_data.byteslice(offset, size).force_encoding(Encoding::UTF_8)
        end
      end

      # Take in whatever other writers appended since the last look. Caller holds the mutex. Only the verified prefix
      # is kept in memory, so a torn tail another writer later truncates away is never mistaken for data.
      def pack_refresh
        size = File.size(pack_path)
        pack_reset if size < (@scanned || 0) || (@tail && File.binread(pack_path, HEADER, @tail[0]) != @tail[1])
        valid = @scanned || 0
        return if size == valid

        @pack_data = @pack_data.byteslice(0, valid) << File.binread(pack_path, size - valid, valid)
        @scanned = scan(valid)
      rescue SystemCallError
        nil
      end

      def pack_reset
        @pack_data = "".b
        @pack_index = {}
        @scanned = 0
        @tail = nil
      end

      # Index records from +pos+; returns where the walked prefix ends (bad-crc records are walked past, not indexed).
      def scan(pos)
        data = @pack_data
        while pos + HEADER <= data.bytesize
          break unless data.byteslice(pos, 4) == MAGIC

          size, crc = data.byteslice(pos + 4, 8).unpack("NN")
          start = pos + HEADER
          break if start + size > data.bytesize

          @tail = [pos, data.byteslice(pos, HEADER)]
          @pack_index[data.byteslice(pos + 12, 32)] = [start, size] if Zlib.crc32(data.byteslice(start, size)) == crc
          pos = start + size
        end
        pos
      end

      def pack_write(entries)
        FileUtils.mkdir_p(@dir)
        File.open(pack_path, File::RDWR | File::CREAT | File::BINARY, 0o644) do |f|
          f.set_encoding(Encoding::BINARY, nil) # Rails sets default_internal; a pack must never be transcoded
          f.flock(File::LOCK_EX)
          @mutex.synchronize do
            pack_refresh
            valid = @scanned || 0
            f.truncate(valid) if f.size > valid # torn tail from a crashed writer
            f.truncate(0).tap { pack_reset } if valid > PACK_LIMIT
            f.seek(0, IO::SEEK_END)
            fresh = entries.reject { |key, _| @pack_index.key?(key) }
            f.write(fresh.map { |key, value| record(key, value) }.join) unless fresh.empty?
            pack_refresh
          end
        end
      rescue SystemCallError
        nil # read-only tmp: the in-process layer still serves
      end

      def record(key, value)
        body = value.b
        MAGIC + [body.bytesize, Zlib.crc32(body)].pack("NN") + key.b + body
      end
    end
  end
end
