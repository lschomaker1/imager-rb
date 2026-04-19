#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "io/console"
require "json"
require "open3"
require "rbconfig"
require "rexml/document"
require "shellwords"
require "time"

module ImagerRb
  VERSION = "0.1.0"
  CHUNK_SIZE = 4 * 1024 * 1024

  Device = Struct.new(:path, :name, :size, :kind, :mounts, :details, keyword_init: true)
  DetectionResult = Struct.new(:devices, :errors, keyword_init: true)
  Target = Struct.new(:kind, :local_path, :ssh_host, :remote_path, :port, :identity_file, keyword_init: true)

  module Format
    module_function

    def bytes(value)
      return "unknown size" unless value && value.to_i.positive?

      units = %w[B KiB MiB GiB TiB PiB]
      number = value.to_f
      unit = 0

      while number >= 1024 && unit < units.length - 1
        number /= 1024.0
        unit += 1
      end

      if unit.zero?
        "#{number.to_i} #{units[unit]}"
      else
        format("%.1f %s", number, units[unit])
      end
    end

    def duration(seconds)
      return "--:--" unless seconds && seconds.finite? && seconds >= 0

      seconds = seconds.to_i
      hours = seconds / 3600
      minutes = (seconds % 3600) / 60
      secs = seconds % 60

      if hours.positive?
        format("%d:%02d:%02d", hours, minutes, secs)
      else
        format("%02d:%02d", minutes, secs)
      end
    end

    def rate(bytes_per_second)
      "#{bytes(bytes_per_second)}/s"
    end
  end

  class Tui
    def initialize
      @out = $stdout
      @in = $stdin
    end

    def clear
      @out.print "\e[2J\e[H"
    end

    def intro
      clear
      header("Before You Start")
      puts "This creates a raw byte-for-byte image of the selected source."
      puts
      puts "Notes:"
      puts "  - Raw drive access usually requires Administrator/root privileges."
      puts "  - Mounted drives can change while being copied. Unmount or stop writes for a consistent image."
      puts "  - The source is opened read-only. The destination file can still overwrite an existing image."
      puts "  - Remote output uses ssh and writes to a file on a POSIX-like server."
      puts
      puts "Press Enter to continue."
      @in.gets
    end

    def header(title)
      width = terminal_width
      puts "Imager RB #{ImagerRb::VERSION}"
      puts "=" * [width, 72].min
      puts title
      puts
    end

    def choose(title, items, subtitle: nil)
      return nil if items.empty?

      selected = 0

      loop do
        clear
        header(title)
        if subtitle && !subtitle.empty?
          wrapped_lines(subtitle, terminal_width).each { |line| puts line }
          puts
        end

        visible_items(items, selected).each do |item, index|
          marker = index == selected ? ">" : " "
          number = index < 9 ? "#{index + 1}." : "  "
          label = fit(item.fetch(:label), terminal_width - 7)
          puts "#{marker} #{number} #{label}"

          detail = item[:detail]
          puts "       #{fit(detail, terminal_width - 7)}" if detail && !detail.empty?
        end

        puts
        puts "Use arrow keys, Enter, numbers 1-9, r to refresh when shown, or q to quit."

        key = read_key
        case key
        when :up
          selected = (selected - 1) % items.length
        when :down
          selected = (selected + 1) % items.length
        when :home
          selected = 0
        when :end
          selected = items.length - 1
        when :page_up
          selected = [selected - 10, 0].max
        when :page_down
          selected = [selected + 10, items.length - 1].min
        when :enter
          return items[selected][:value]
        when "q", "Q", :escape
          return nil
        when "r", "R"
          refresh_item = items.find { |item| item[:value] == :refresh }
          return :refresh if refresh_item
        else
          if key.is_a?(String) && key.match?(/\A[1-9]\z/)
            index = key.to_i - 1
            return items[index][:value] if items[index]
          end
        end
      end
    end

    def ask(title, prompt, default: nil, allow_empty: false)
      loop do
        clear
        header(title)
        print prompt
        print " [#{default}]" if default && !default.to_s.empty?
        print ": "
        line = @in.gets
        raise Interrupt unless line

        value = line.chomp
        value = default.to_s if value.empty? && default
        return value if allow_empty || !value.strip.empty?

        puts
        puts "Please enter a value."
        pause
      end
    end

    def confirm(title, message, default: false)
      suffix = default ? "[Y/n]" : "[y/N]"

      loop do
        clear
        header(title)
        wrapped_lines(message, terminal_width).each { |line| puts line }
        puts
        print "#{suffix}: "
        line = @in.gets
        raise Interrupt unless line

        value = line.strip.downcase
        return default if value.empty?
        return true if %w[y yes].include?(value)
        return false if %w[n no].include?(value)
      end
    end

    def confirm_exact(title, message, phrase)
      clear
      header(title)
      wrapped_lines(message, terminal_width).each { |line| puts line }
      puts
      puts "Type #{phrase.inspect} to start."
      print "> "
      line = @in.gets
      raise Interrupt unless line

      line.chomp == phrase
    end

    def notice(title, message)
      clear
      header(title)
      wrapped_lines(message.to_s, terminal_width).each { |line| puts line }
      puts
      pause
    end

    def pause
      puts "Press Enter to continue."
      @in.gets
    end

    def progress(source, target, copied, total, started_at)
      clear
      header("Creating Image")

      elapsed = Time.now - started_at
      speed = elapsed.positive? ? copied / elapsed : 0
      percent = total && total.positive? ? copied.to_f / total : nil
      eta = percent && speed.positive? ? (total - copied) / speed : nil

      puts "Source:      #{fit(source, terminal_width - 13)}"
      puts "Destination: #{fit(target, terminal_width - 13)}"
      puts
      puts progress_bar(percent)
      puts
      if total && total.positive?
        puts "Copied:      #{Format.bytes(copied)} of #{Format.bytes(total)}"
        puts "Complete:    #{format('%.1f', percent * 100)}%"
      else
        puts "Copied:      #{Format.bytes(copied)}"
        puts "Complete:    unknown"
      end
      puts "Speed:       #{Format.rate(speed)}"
      puts "Elapsed:     #{Format.duration(elapsed)}"
      puts "ETA:         #{Format.duration(eta)}"
      puts
      puts "Press Ctrl-C to cancel."
    end

    def terminal_width
      IO.console&.winsize&.last || 80
    rescue StandardError
      80
    end

    private

    def read_key
      char = @in.getch
      return :enter if char == "\r" || char == "\n"
      return :backspace if char == "\b" || char == "\u007f"
      raise Interrupt if char == "\u0003"

      if char == "\e"
        sequence = +""
        while IO.select([@in], nil, nil, 0.01)
          sequence << @in.getch
          break if sequence.length >= 5
        end

        return :up if sequence == "[A" || sequence == "OA"
        return :down if sequence == "[B" || sequence == "OB"
        return :right if sequence == "[C" || sequence == "OC"
        return :left if sequence == "[D" || sequence == "OD"
        return :home if sequence == "[H" || sequence == "OH" || sequence == "[1~"
        return :end if sequence == "[F" || sequence == "OF" || sequence == "[4~"
        return :page_up if sequence == "[5~"
        return :page_down if sequence == "[6~"

        return :escape
      end

      if char == "\x00" || char == "\xE0"
        code = @in.getch
        return :up if code == "H"
        return :down if code == "P"
        return :left if code == "K"
        return :right if code == "M"
        return :home if code == "G"
        return :end if code == "O"
        return :page_up if code == "I"
        return :page_down if code == "Q"
      end

      char
    end

    def progress_bar(percent)
      width = [[terminal_width - 12, 12].max, 54].min

      if percent
        filled = (width * percent).floor.clamp(0, width)
        "[#{"#" * filled}#{"." * (width - filled)}]"
      else
        tick = (Time.now.to_f * 8).to_i % width
        bar = "." * width
        bar[tick] = "#"
        "[#{bar}]"
      end
    end

    def visible_items(items, selected)
      rows = [terminal_height - 10, 6].max
      rows = [rows, items.length].min
      start = [[selected - rows / 2, 0].max, items.length - rows].min
      items.each_with_index.to_a[start, rows]
    end

    def terminal_height
      IO.console&.winsize&.first || 24
    rescue StandardError
      24
    end

    def fit(text, width)
      value = text.to_s.gsub(/\s+/, " ")
      return value if value.length <= width
      return value[0, width] if width < 4

      "#{value[0, width - 3]}..."
    end

    def wrapped_lines(text, width)
      text.to_s.split("\n").flat_map do |line|
        words = line.split(/\s+/)
        next [""] if words.empty?

        words.each_with_object([""]) do |word, lines|
          if lines.last.empty?
            lines[-1] = word
          elsif lines.last.length + word.length + 1 <= width
            lines[-1] = "#{lines.last} #{word}"
          else
            lines << word
          end
        end
      end
    end
  end

  class DriveDetector
    def detect
      case host_os
      when /mswin|mingw|cygwin/
        detect_windows
      when /darwin/
        detect_macos
      else
        detect_linux
      end
    rescue StandardError => e
      DetectionResult.new(devices: [], errors: ["Drive detection failed: #{e.message}"])
    end

    private

    def host_os
      RbConfig::CONFIG["host_os"]
    end

    def detect_windows
      script = <<~POWERSHELL
        $ErrorActionPreference = "SilentlyContinue"
        $items = @(Get-CimInstance Win32_DiskDrive | ForEach-Object {
          $disk = $_
          $mounts = @()
          $parts = @(Get-CimAssociatedInstance -InputObject $disk -Association Win32_DiskDriveToDiskPartition)
          foreach ($part in $parts) {
            $logical = @(Get-CimAssociatedInstance -InputObject $part -Association Win32_LogicalDiskToPartition)
            foreach ($ld in $logical) {
              if ($ld.DeviceID) { $mounts += $ld.DeviceID }
            }
          }

          [PSCustomObject]@{
            DeviceID = $disk.DeviceID
            Index = $disk.Index
            Model = $disk.Model
            Size = [UInt64]$disk.Size
            InterfaceType = $disk.InterfaceType
            MediaType = $disk.MediaType
            SerialNumber = $disk.SerialNumber
            Mounts = @($mounts | Select-Object -Unique)
          }
        })
        $items | ConvertTo-Json -Depth 5
      POWERSHELL

      out, err, status = Open3.capture3("powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script)
      return DetectionResult.new(devices: [], errors: ["PowerShell drive detection failed: #{err.strip}"]) unless status.success?

      rows = parse_json_array(out)
      devices = rows.map do |row|
        index = row["Index"]
        path = row["DeviceID"].to_s
        path = "\\\\.\\PhysicalDrive#{index}" if path.empty? && !index.nil?
        mounts = array_value(row["Mounts"]).map(&:to_s).reject(&:empty?)
        detail = [
          row["InterfaceType"],
          row["MediaType"],
          row["SerialNumber"] && "serial #{row["SerialNumber"]}"
        ].compact.join(", ")

        Device.new(
          path: path,
          name: row["Model"].to_s.empty? ? "PhysicalDrive#{index}" : row["Model"].to_s.strip,
          size: integer_or_nil(row["Size"]),
          kind: "disk",
          mounts: mounts,
          details: detail
        )
      end.reject { |device| device.path.empty? }

      DetectionResult.new(devices: devices, errors: [])
    rescue Errno::ENOENT
      DetectionResult.new(devices: [], errors: ["powershell was not found. Use manual source path entry."])
    rescue JSON::ParserError => e
      DetectionResult.new(devices: [], errors: ["PowerShell returned unreadable drive data: #{e.message}"])
    end

    def detect_linux
      out, err, status = Open3.capture3(
        "lsblk", "-J", "-b", "-o",
        "NAME,PATH,SIZE,MODEL,SERIAL,TYPE,TRAN,MOUNTPOINTS,RM,RO,LABEL,FSTYPE"
      )
      return DetectionResult.new(devices: fallback_unix_devices, errors: ["lsblk failed: #{err.strip}"]) unless status.success?

      data = JSON.parse(out)
      devices = []
      Array(data["blockdevices"]).each do |node|
        collect_linux_device(node, devices)
      end

      DetectionResult.new(devices: devices, errors: [])
    rescue Errno::ENOENT
      DetectionResult.new(devices: fallback_unix_devices, errors: ["lsblk was not found. Showing basic /dev candidates."])
    rescue JSON::ParserError => e
      DetectionResult.new(devices: fallback_unix_devices, errors: ["lsblk returned unreadable data: #{e.message}"])
    end

    def detect_macos
      out, err, status = Open3.capture3("diskutil", "list", "-plist")
      return DetectionResult.new(devices: [], errors: ["diskutil failed: #{err.strip}"]) unless status.success?

      plist = parse_plist(out)
      devices = []

      Array(plist["AllDisksAndPartitions"]).each do |disk|
        add_macos_device(disk, devices, "disk")
        Array(disk["Partitions"]).each do |partition|
          add_macos_device(partition, devices, "partition")
        end
      end

      DetectionResult.new(devices: devices, errors: [])
    rescue Errno::ENOENT
      DetectionResult.new(devices: fallback_unix_devices, errors: ["diskutil was not found. Showing basic /dev candidates."])
    rescue REXML::ParseException => e
      DetectionResult.new(devices: fallback_unix_devices, errors: ["diskutil returned unreadable plist data: #{e.message}"])
    end

    def collect_linux_device(node, devices)
      type = node["type"].to_s
      path = node["path"].to_s

      if %w[disk part].include?(type) && !path.empty?
        own_mounts = mountpoints_from(node)
        child_mounts = Array(node["children"]).flat_map { |child| mountpoints_deep(child) }
        details = [
          type,
          node["tran"],
          node["model"],
          node["label"] && "label #{node["label"]}",
          node["fstype"],
          truthy?(node["rm"]) && "removable",
          truthy?(node["ro"]) && "read-only"
        ].compact.join(", ")

        devices << Device.new(
          path: path,
          name: [node["model"], node["name"]].compact.join(" ").strip,
          size: integer_or_nil(node["size"]),
          kind: type,
          mounts: (own_mounts + child_mounts).uniq,
          details: details
        )
      end

      Array(node["children"]).each { |child| collect_linux_device(child, devices) }
    end

    def mountpoints_deep(node)
      mountpoints_from(node) + Array(node["children"]).flat_map { |child| mountpoints_deep(child) }
    end

    def mountpoints_from(node)
      values = []
      values.concat(array_value(node["mountpoints"]))
      values << node["mountpoint"] if node["mountpoint"]
      values.compact.map(&:to_s).reject(&:empty?)
    end

    def add_macos_device(row, devices, kind)
      id = row["DeviceIdentifier"].to_s
      return if id.empty?

      name = row["VolumeName"] || row["Content"] || id
      mounts = [row["MountPoint"]].compact
      details = [kind, row["Content"]].compact.join(", ")

      devices << Device.new(
        path: "/dev/r#{id}",
        name: name.to_s,
        size: integer_or_nil(row["Size"]),
        kind: kind,
        mounts: mounts,
        details: details
      )
    end

    def parse_json_array(value)
      parsed = JSON.parse(value.to_s.empty? ? "[]" : value)
      parsed.is_a?(Array) ? parsed : [parsed]
    end

    def parse_plist(xml)
      doc = REXML::Document.new(xml)
      root = doc.root
      value_node = root.elements.to_a.find { |node| node.is_a?(REXML::Element) }
      plist_value(value_node)
    end

    def plist_value(node)
      case node.name
      when "dict"
        children = node.elements.to_a
        hash = {}
        children.each_slice(2) do |key_node, value_node|
          hash[key_node.text.to_s] = plist_value(value_node)
        end
        hash
      when "array"
        node.elements.map { |child| plist_value(child) }
      when "string"
        node.text.to_s
      when "integer"
        node.text.to_i
      when "real"
        node.text.to_f
      when "true"
        true
      when "false"
        false
      else
        node.text.to_s
      end
    end

    def fallback_unix_devices
      patterns = %w[
        /dev/sd?
        /dev/nvme?n?
        /dev/vd?
        /dev/xvd?
        /dev/hd?
        /dev/rdisk?
      ]

      patterns.flat_map { |pattern| Dir.glob(pattern) }.uniq.sort.map do |path|
        Device.new(
          path: path,
          name: File.basename(path),
          size: nil,
          kind: "device",
          mounts: [],
          details: "basic fallback candidate"
        )
      end
    end

    def integer_or_nil(value)
      return nil if value.nil? || value.to_s.empty?

      Integer(value)
    rescue ArgumentError, TypeError
      nil
    end

    def array_value(value)
      return [] if value.nil?
      return value if value.is_a?(Array)

      [value]
    end

    def truthy?(value)
      value == true || value.to_s == "1" || value.to_s.downcase == "true"
    end
  end

  class ImageJob
    def initialize(source:, target:, progress:)
      @source = source
      @target = target
      @progress = progress
    end

    def perform
      started_at = Time.now
      copied = 0
      total = @source.size
      last_update = Time.at(0)

      File.open(@source.path, "rb") do |input|
        input.binmode

        writer = open_writer
        begin
          loop do
            remaining = total && total.positive? ? total - copied : nil
            break if remaining && remaining <= 0

            chunk_size = remaining ? [CHUNK_SIZE, remaining].min : CHUNK_SIZE
            chunk = input.read(chunk_size)
            break if chunk.nil? || chunk.empty?

            writer.write(chunk)
            copied += chunk.bytesize

            now = Time.now
            if now - last_update >= 0.2
              @progress.call(copied, total, started_at)
              last_update = now
            end
          end

          writer.close_success
        ensure
          writer.close
        end
      end

      @progress.call(copied, total, started_at)
      copied
    end

    private

    def open_writer
      if @target.kind == :local
        LocalWriter.new(@target.local_path)
      else
        RemoteWriter.new(@target)
      end
    end
  end

  class LocalWriter
    def initialize(path)
      @file = File.open(path, File::WRONLY | File::CREAT | File::TRUNC | File::BINARY, 0o600)
    end

    def write(chunk)
      @file.write(chunk)
    end

    def close_success
      @file.flush
      @file.fsync
    rescue SystemCallError, IOError
      nil
    end

    def close
      @file.close unless @file.closed?
    end
  end

  class RemoteWriter
    def initialize(target)
      @target = target
      @stdin = nil
      @stdout_thread = nil
      @stderr_thread = nil
      @wait_thread = nil
      start
    end

    def write(chunk)
      @stdin.write(chunk)
    end

    def close_success
      @stdin.close unless @stdin.closed?
      stdout = @stdout_thread.value
      stderr = @stderr_thread.value
      status = @wait_thread.value

      return if status.success?

      message = stderr.to_s.strip
      message = stdout.to_s.strip if message.empty?
      message = "ssh exited with status #{status.exitstatus}" if message.empty?
      raise RuntimeError, message
    end

    def close
      @stdin.close if @stdin && !@stdin.closed?
    rescue IOError, SystemCallError
      nil
    end

    private

    def start
      @stdin, stdout, stderr, @wait_thread = Open3.popen3(*ssh_args)
      @stdout_thread = Thread.new { stdout.read.to_s }
      @stderr_thread = Thread.new { stderr.read.to_s }
    rescue Errno::ENOENT
      raise RuntimeError, "ssh was not found in PATH"
    end

    def ssh_args
      args = ["ssh"]
      args.concat(["-p", @target.port.to_s]) if @target.port && @target.port.to_s != "22"
      args.concat(["-i", @target.identity_file]) if @target.identity_file && !@target.identity_file.empty?
      args << @target.ssh_host
      args << remote_command(@target.remote_path)
      args
    end

    def remote_command(path)
      quoted_path = shell_single_quote(path)
      [
        "dest=#{quoted_path}",
        'case "$dest" in "~/"*) dest="$HOME/${dest#~/}" ;; esac',
        'dir=$(dirname -- "$dest")',
        '[ "$dir" = "." ] || mkdir -p -- "$dir"',
        'cat > "$dest"'
      ].join("; ")
    end

    def shell_single_quote(value)
      "'#{value.to_s.gsub("'", "'\\\\''")}'"
    end
  end

  class LocalSpace
    def self.free_bytes(path)
      new.free_bytes(path)
    end

    def free_bytes(path)
      if windows?
        windows_free_bytes(path)
      else
        unix_free_bytes(path)
      end
    rescue StandardError
      nil
    end

    private

    def windows?
      RbConfig::CONFIG["host_os"].match?(/mswin|mingw|cygwin/)
    end

    def windows_free_bytes(path)
      drive = File.expand_path(path)[/\A[A-Za-z]:/]
      return nil unless drive

      escaped = drive.upcase.gsub("'", "''")
      script = "(Get-CimInstance Win32_LogicalDisk -Filter \"DeviceID='#{escaped}'\").FreeSpace"
      out, _err, status = Open3.capture3("powershell", "-NoProfile", "-Command", script)
      return nil unless status.success?

      Integer(out.strip)
    rescue ArgumentError
      nil
    end

    def unix_free_bytes(path)
      parent = File.directory?(path) ? path : File.dirname(path)
      out, _err, status = Open3.capture3("df", "-Pk", parent)
      return nil unless status.success?

      line = out.lines[1]
      return nil unless line

      Integer(line.split[3]) * 1024
    rescue ArgumentError
      nil
    end
  end

  class App
    def initialize
      @ui = Tui.new
      @detector = DriveDetector.new
    end

    def run
      @ui.intro
      source = choose_source
      return unless source

      unless confirm_source(source)
        @ui.notice("Canceled", "No image was created.")
        return
      end

      target = choose_target(source)
      return unless target

      return unless final_confirmation(source, target)

      run_job(source, target)
    rescue Interrupt
      @ui.notice("Canceled", "The operation was canceled.")
    rescue StandardError => e
      @ui.notice("Error", friendly_error(e))
    end

    private

    def choose_source
      loop do
        result = @detector.detect
        items = result.devices.map { |device| source_item(device) }
        items << {
          label: "Enter source path manually",
          detail: manual_hint,
          value: :manual
        }
        items << { label: "Refresh drive list", detail: "Run OS drive detection again.", value: :refresh }
        items << { label: "Quit", detail: "", value: :quit }

        subtitle = "Select the drive or partition to image."
        subtitle = "#{subtitle}\nDetection note: #{result.errors.join('; ')}" unless result.errors.empty?

        choice = @ui.choose("Choose Source", items, subtitle: subtitle)
        return nil if choice.nil? || choice == :quit
        next if choice == :refresh

        if choice == :manual
          source = manual_source
          next unless source

          return source
        end

        return choice
      end
    end

    def source_item(device)
      mounted = device.mounts.empty? ? "not mounted or no mount shown" : "mounted: #{device.mounts.join(', ')}"
      label = "#{device.path}  #{Format.bytes(device.size)}"
      detail = [device.name, device.details, mounted].reject(&:empty?).join(" | ")
      { label: label, detail: detail, value: device }
    end

    def manual_source
      path = @ui.ask("Manual Source", "Raw source path")
      size = nil
      if File.file?(path)
        size = File.size(path)
      else
        size_text = @ui.ask(
          "Manual Source",
          "Known source size in bytes, or leave blank for unknown",
          allow_empty: true
        )
        size = Integer(size_text) if size_text && !size_text.strip.empty?
      end

      Device.new(
        path: path,
        name: "Manual source",
        size: size,
        kind: "manual",
        mounts: [],
        details: "manual entry"
      )
    rescue ArgumentError
      @ui.notice("Invalid Size", "The source size must be a whole number of bytes.")
      nil
    end

    def confirm_source(source)
      message = [
        "Source path: #{source.path}",
        "Name: #{source.name}",
        "Size: #{Format.bytes(source.size)}",
        "Mounts: #{source.mounts.empty? ? 'none shown' : source.mounts.join(', ')}",
        "",
        "If this drive is mounted and actively changing, the image may not be consistent."
      ].join("\n")

      @ui.confirm("Confirm Source", message, default: false)
    end

    def choose_target(source)
      choice = @ui.choose(
        "Choose Destination",
        [
          { label: "Local image file", detail: "Write a raw .img file on this computer.", value: :local },
          { label: "SSH remote image file", detail: "Stream directly to user@server:/path/file.img using ssh.", value: :remote }
        ],
        subtitle: "The destination is where the disk image will be written."
      )

      case choice
      when :local
        local_target(source)
      when :remote
        remote_target(source)
      else
        nil
      end
    end

    def local_target(source)
      default = File.expand_path(default_image_name(source))
      path = File.expand_path(@ui.ask("Local Destination", "Output image path", default: default))
      parent = File.dirname(path)

      if File.directory?(path)
        @ui.notice("Invalid Destination", "The destination must be a file path, not a directory.")
        return nil
      end

      if same_local_path?(source.path, path)
        @ui.notice("Invalid Destination", "The destination path is the same as the source path.")
        return nil
      end

      unless Dir.exist?(parent)
        create = @ui.confirm("Create Directory", "#{parent} does not exist. Create it?", default: true)
        return nil unless create

        FileUtils.mkdir_p(parent)
      end

      if File.exist?(path)
        overwrite = @ui.confirm("Overwrite File", "#{path} already exists. Overwrite it?", default: false)
        return nil unless overwrite
      end

      free = LocalSpace.free_bytes(path)
      if source.size && free && free < source.size
        message = "The destination filesystem appears to have #{Format.bytes(free)} free, but the source is #{Format.bytes(source.size)}. Continue anyway?"
        return nil unless @ui.confirm("Low Space Warning", message, default: false)
      end

      Target.new(kind: :local, local_path: path)
    end

    def remote_target(source)
      host = @ui.ask("SSH Destination", "SSH host, for example user@example.com")
      path = @ui.ask("SSH Destination", "Remote image path", default: "~/#{default_image_name(source)}")
      port_text = @ui.ask("SSH Destination", "SSH port", default: "22")
      identity = @ui.ask("SSH Destination", "Identity key path, or leave blank", allow_empty: true)

      port = Integer(port_text)
      identity = File.expand_path(identity) unless identity.strip.empty?

      unless command_available?("ssh")
        @ui.notice("Missing ssh", "ssh was not found in PATH.")
        return nil
      end

      Target.new(
        kind: :remote,
        ssh_host: host,
        remote_path: path,
        port: port,
        identity_file: identity
      )
    rescue ArgumentError
      @ui.notice("Invalid Port", "The SSH port must be a number.")
      nil
    end

    def final_confirmation(source, target)
      destination = target.kind == :local ? target.local_path : "#{target.ssh_host}:#{target.remote_path}"
      message = [
        "Ready to create a raw image.",
        "",
        "Source:      #{source.path}",
        "Destination: #{destination}",
        "Size:        #{Format.bytes(source.size)}",
        "",
        "This will overwrite the destination file if it exists."
      ].join("\n")

      @ui.confirm_exact("Final Confirmation", message, "YES")
    end

    def run_job(source, target)
      destination = target.kind == :local ? target.local_path : "#{target.ssh_host}:#{target.remote_path}"
      job = ImageJob.new(
        source: source,
        target: target,
        progress: lambda do |copied, total, started_at|
          @ui.progress(source.path, destination, copied, total, started_at)
        end
      )

      copied = job.perform
      @ui.notice("Done", "Image complete.\n\nCopied #{Format.bytes(copied)} to #{destination}.")
    end

    def default_image_name(source)
      safe_name = File.basename(source.path.to_s).gsub(/[^A-Za-z0-9._-]+/, "_")
      safe_name = "disk" if safe_name.empty?
      "image-#{safe_name}-#{Time.now.strftime('%Y%m%d-%H%M%S')}.img"
    end

    def manual_hint
      if windows?
        "Example: \\\\.\\PhysicalDrive2"
      elsif macos?
        "Example: /dev/rdisk2"
      else
        "Example: /dev/sdb or /dev/nvme0n1"
      end
    end

    def command_available?(command)
      _out, _err, status = Open3.capture3(command, "-V")
      status.success? || status.exitstatus
    rescue Errno::ENOENT
      false
    end

    def same_local_path?(left, right)
      return true if left.to_s == right.to_s

      if File.exist?(left) && File.exist?(right)
        return File.identical?(left, right)
      end

      expanded_left = File.expand_path(left)
      expanded_right = File.expand_path(right)
      windows? ? expanded_left.casecmp?(expanded_right) : expanded_left == expanded_right
    rescue StandardError
      false
    end

    def friendly_error(error)
      case error
      when Errno::EACCES
        "Permission denied while opening the source or destination. Run this as Administrator/root, or choose a path you can write."
      when Errno::EBUSY
        "The source device is busy. Close programs using it, unmount it if possible, then try again."
      when Errno::ENOENT
        "Path not found: #{error.message}"
      when Errno::ENOSPC
        "The destination ran out of space."
      when Errno::EPIPE
        "The remote ssh connection closed before the image finished."
      else
        error.message
      end
    end

    def windows?
      RbConfig::CONFIG["host_os"].match?(/mswin|mingw|cygwin/)
    end

    def macos?
      RbConfig::CONFIG["host_os"].match?(/darwin/)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  ImagerRb::App.new.run
end
