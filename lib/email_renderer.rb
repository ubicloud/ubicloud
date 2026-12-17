# frozen_string_literal: true

require "roda"
require "tilt"
require "tilt/erubi"

class EmailRenderer < Roda
  plugin :render, escape: true, template_opts: {chain_appends: !defined?(SimpleCov), freeze: true, skip_compiled_encoding_detection: true, scope_class: self, default_fixed_locals: "()", extract_fixed_locals: true}, assume_fixed_locals: true
  plugin :part
  plugin :mailer, terminal: true

  route do |r|
    r.mail "" do |receiver, subject, greeting: nil, body: nil, button_title: nil, button_link: nil, author_name: "Ubicloud", cc: nil, bcc: nil, reply_to: nil, attachments: [].freeze|
      no_mail! if Array(receiver).compact.empty?
      from Config.mail_from
      to receiver
      subject subject
      cc cc
      bcc bcc
      response.mail.reply_to reply_to

      attachments.each do |name, file|
        add_file filename: name, content: file
      end

      text_part(
        "#{greeting}\n#{Array(body).join("\n")}\n#{button_link}",
        "Content-Type" => "text/plain; charset=UTF-8",
      )

      html_part(
        part("email/layout", subject:, greeting:, body:, button_title:, button_link:, author_name:),
        "Content-Type" => "text/html; charset=UTF-8",
      )
    end
  end
end
