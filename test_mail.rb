# frozen_string_literal: true

# Reproduces https://bugs.ruby-lang.org/issues/13018
#
# Starts the ClosingSmtpServer (which accepts a message then closes the
# connection before QUIT) and tries to deliver a mail through it using both:
#   1. raw Net::SMTP
#   2. the `mail` gem (Mail.deliver)
#
# For each, it prints the exact exception class + message that bubbles up,
# so we can see what error the application code has to deal with.

require 'net/smtp'
require 'mail'
require_relative 'smtp_server'

FROM = 'sender@test.local'
TO   = 'recipient@test.local'

MESSAGE = <<~EOM
  From: #{FROM}
  To: #{TO}
  Subject: bug 13018 repro

  This message is accepted by the server, which then closes the
  connection before the client can send QUIT.
EOM

def banner(title)
  puts
  puts '=' * 72
  puts title
  puts '=' * 72
end

def report(label)
  yield
  puts ">> #{label}: NO ERROR (delivery returned normally)"
rescue Exception => e # rubocop:disable Lint/RescueException
  puts ">> #{label}: RAISED #{e.class} - #{e.message}"
  frames = (e.backtrace || []).grep(/net.smtp|\bmail\b|smtp\.rb/)
  frames.first(3).each { |f| puts "     at #{f}" }

  # Determine WHERE in the SMTP conversation it blew up. If the topmost
  # net/smtp frame is inside #data, the failure happened while reading the
  # response to the message body -> the message was NOT confirmed delivered.
  # If it is inside #getok/#do_finish (the QUIT exchange), the "250 OK" for
  # the message was already received -> the message WAS delivered, and this
  # exception is a *false failure* (the essence of bug 13018).
  joined = frames.join("\n")
  if joined =~ /Net::SMTP#data/
    puts '     => failed reading the DATA response: message NOT confirmed accepted'
  elsif joined =~ /getok|do_finish|#finish|#quit/i
    puts '     => failed on the QUIT exchange AFTER "250 OK": message WAS delivered'
    puts '        (bug 13018: a delivered message surfaces as an exception)'
  end
end

def deliver_with_net_smtp(port)
  smtp = Net::SMTP.new('127.0.0.1', port)
  smtp.open_timeout = 5
  smtp.read_timeout = 5
  smtp.start('localhost') do |s|
    s.send_message(MESSAGE, FROM, TO)
  end
end

def deliver_with_mail_gem(port)
  Mail.defaults do
    delivery_method :smtp,
                    address: '127.0.0.1',
                    port: port,
                    openssl_verify_mode: 'none',
                    enable_starttls_auto: false
  end

  mail = Mail.new do
    from    FROM
    to      TO
    subject 'bug 13018 repro (mail gem)'
    body    'Server closes connection before QUIT.'
  end
  mail.deliver!
end

def run(behavior)
  banner "BEHAVIOR: #{behavior}"

  server = ClosingSmtpServer.new(port: 0, behavior: behavior)
  port = server.start
  report("Net::SMTP   [#{behavior}]") { deliver_with_net_smtp(port) }
  server.stop

  server = ClosingSmtpServer.new(port: 0, behavior: behavior)
  port = server.start
  report("mail gem    [#{behavior}]") { deliver_with_mail_gem(port) }
  server.stop
end

puts "Ruby #{RUBY_VERSION}, net-smtp #{Net::SMTP::VERSION}, mail #{Mail::VERSION::STRING}"

%i[close_after_data reset_after_data close_before_resp].each do |behavior|
  run(behavior)
end

puts
puts 'Done.'
