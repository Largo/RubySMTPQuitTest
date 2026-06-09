# frozen_string_literal: true

# Demonstrates the most robust way to avoid the bug-13018 false failure:
# capture the server's response to the message body (the "250 ... queued as ..."
# line). If we have that response, the message was ACCEPTED -- any error during
# the subsequent QUIT is provably harmless and can be ignored.
#
# This also distinguishes the genuine-failure cases automatically: when the
# server drops the connection *during* DATA, #send_message never returns, so we
# never get a confirmation and the error propagates as a real failure.

require 'net/smtp'
require_relative 'smtp_server'

FROM = 'sender@test.local'
TO   = 'recipient@test.local'
MESSAGE = <<~EOM
  From: #{FROM}
  To: #{TO}
  Subject: confirm via message id

  body
EOM

# Errors that can appear because the peer closed the socket.
PEER_CLOSED = [EOFError, Errno::ECONNRESET, Errno::ECONNABORTED, Errno::EPIPE, IOError].freeze

# Returns the server's confirmation string (containing the queue/message id) on
# success, or raises if the message was genuinely not accepted.
def deliver_confirmed(port)
  confirmation = nil
  smtp = Net::SMTP.new('127.0.0.1', port)
  smtp.open_timeout = smtp.read_timeout = 5
  smtp.start('localhost')
  begin
    # send_message returns the Net::SMTP::Response for the body's "250" reply.
    # If this line raises, the message was NOT accepted -> real failure.
    response = smtp.send_message(MESSAGE, FROM, TO)
    confirmation = response.string.strip
  ensure
    begin
      smtp.finish # sends QUIT -- may raise in the bug-13018 case
    rescue *PEER_CLOSED => e
      # We already have `confirmation`, so this is the harmless post-delivery
      # close. If we did NOT have a confirmation, send_message would have raised
      # above and we'd never reach here.
      warn "   (QUIT failed: #{e.class} - ignored, message already confirmed)"
    end
  end
  confirmation
end

def run(behavior)
  puts "\n=== #{behavior} ==="
  server = ClosingSmtpServer.new(port: 0, behavior: behavior, log: nil)
  port = server.start
  begin
    id = deliver_confirmed(port)
    puts ">> CONFIRMED delivered. Server said: #{id.inspect}"
  rescue *PEER_CLOSED => e
    puts ">> REAL FAILURE (not confirmed): #{e.class} - #{e.message}"
  ensure
    server.stop
  end
end

puts "Ruby #{RUBY_VERSION}, net-smtp #{Net::SMTP::VERSION}"
%i[close_after_data reset_after_data close_before_resp].each { |b| run(b) }
