# frozen_string_literal: true

# Minimal test SMTP server that reproduces the scenario from
# https://bugs.ruby-lang.org/issues/13018
#
# It speaks just enough SMTP to accept a single message, acknowledges the
# message with "250 OK" after the terminating dot, and then immediately
# CLOSES the connection — before the client gets a chance to send QUIT.
#
# Usage:
#   server = ClosingSmtpServer.new(port: 2525)
#   server.start            # spawns a background thread, returns the bound port
#   ... run a client ...
#   server.stop
#
# The `behavior:` option controls *when/how* the socket is closed so we can
# probe the different error conditions:
#
#   :close_after_data  -> send "250 OK" to the message, then close the socket
#                         (this is the exact bug-13018 case: QUIT never lands)
#   :close_before_resp -> read the message but close WITHOUT sending "250"
#   :reset_after_data  -> send "250 OK", then hard-reset (RST) the connection

require 'socket'

class ClosingSmtpServer
  attr_reader :port

  def initialize(port: 0, behavior: :close_after_data, log: $stdout)
    @port = port
    @behavior = behavior
    @log = log
    @server = nil
    @thread = nil
  end

  def start
    @server = TCPServer.new('127.0.0.1', @port)
    @port = @server.addr[1]
    log "listening on 127.0.0.1:#{@port} (behavior=#{@behavior})"
    @thread = Thread.new { accept_loop }
    @port
  end

  def stop
    @thread&.kill
    @server&.close
  rescue StandardError
    # ignore teardown races
  end

  private

  def accept_loop
    loop do
      client = @server.accept
      handle(client)
    rescue StandardError => e
      log "accept loop error: #{e.class}: #{e.message}"
    end
  end

  def handle(client)
    send_line(client, '220 test.local ESMTP closing-server')

    loop do
      line = client.gets
      break if line.nil?

      cmd = line.strip
      log "C: #{cmd.inspect}"

      case cmd
      when /\AEHLO/i, /\AHELO/i
        # Advertise no AUTH/STARTTLS to keep the exchange simple.
        send_line(client, '250-test.local at your service')
        send_line(client, '250 SIZE 10485760')
      when /\AMAIL FROM/i
        send_line(client, '250 2.1.0 Sender OK')
      when /\ARCPT TO/i
        send_line(client, '250 2.1.5 Recipient OK')
      when /\ADATA/i
        send_line(client, '354 Start mail input; end with <CRLF>.<CRLF>')
        read_message_body(client)
        finish_after_data(client)
        return
      when /\AQUIT/i
        send_line(client, '221 2.0.0 Bye')
        client.close
        return
      else
        send_line(client, '250 OK')
      end
    end
  ensure
    begin
      client.close unless client.closed?
    rescue StandardError
      # already gone
    end
  end

  def read_message_body(client)
    loop do
      line = client.gets
      break if line.nil?
      break if line.chomp == '.'
    end
    log 'C: <message body received, terminating dot seen>'
  end

  # This is where the bug scenario is reproduced: we acknowledge the message
  # as accepted, then tear the connection down before QUIT.
  def finish_after_data(client)
    case @behavior
    when :close_after_data
      send_line(client, '250 2.0.0 OK: queued as ABC123')
      log 'S: accepted message, now closing connection (no QUIT handshake)'
      client.close
    when :close_before_resp
      log 'S: closing connection WITHOUT acknowledging the message'
      client.close
    when :reset_after_data
      send_line(client, '250 2.0.0 OK: queued as ABC123')
      log 'S: accepted message, now RESETTING connection'
      # SO_LINGER with timeout 0 makes close() send a RST instead of FIN.
      client.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack('ii'))
      client.close
    else
      raise ArgumentError, "unknown behavior #{@behavior.inspect}"
    end
  end

  def send_line(client, line)
    log "S: #{line.inspect}"
    client.write("#{line}\r\n")
  end

  def log(msg)
    @log&.puts("[server] #{msg}")
  end
end

# Allow running the server standalone for manual testing.
if __FILE__ == $PROGRAM_NAME
  behavior = (ARGV[0] || :close_after_data).to_sym
  port = (ARGV[1] || 2525).to_i
  server = ClosingSmtpServer.new(port: port, behavior: behavior)
  server.start
  puts "Press Ctrl+C to stop."
  sleep
end
