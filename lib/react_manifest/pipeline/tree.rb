module ReactManifest
  module Pipeline
    # Directory listings cached by directory mtime, so a change check is one lstat per directory plus one per file
    # instead of a glob over the whole tree. A directory's mtime moves whenever an entry is added, removed or renamed
    # (editors that save by rename included), and so does its ctime, which tar, rsync -t and cp -p cannot set back;
    # an in-place edit moves only the file's own stat, which callers read.
    # Same file set as Dir.glob("**/*"): dot names skipped, symlinked directories not entered.
    module Tree
      DIRS = {} # rubocop:disable Style/MutableConstant -- dir => [[mtime sec, nsec, ino, ctime sec, nsec], subdirs, files]
      # A listing taken within this many seconds of the directory's mtime may predate a same-tick change on a
      # filesystem with coarse timestamps, so it is not trusted next time.
      RACY = 2

      module_function

      def files(dir)
        out = []
        walk(dir, out)
        out
      end

      def walk(dir, out)
        st = File.lstat(dir)
        sig = [st.mtime.to_i, st.mtime.nsec, st.ino, st.ctime.to_i, st.ctime.nsec]
        hit = DIRS[dir]
        unless hit && hit[0] == sig
          hit = list(dir)
          hit[0] = sig
          Time.now.to_f - st.mtime.to_f > RACY ? DIRS[dir] = hit : DIRS.delete(dir)
        end
        out.concat(hit[2])
        hit[1].each { |sub| walk(sub, out) }
      rescue SystemCallError
        DIRS.delete(dir)
      end

      def list(dir)
        subs = []
        files = []
        Dir.children(dir).sort.each do |name|
          next if name.start_with?(".")

          path = File.join(dir, name)
          File.lstat(path).directory? ? subs << path : files << path
        rescue SystemCallError
          next
        end
        [nil, subs, files]
      end
    end
  end
end
