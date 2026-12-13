# The expiry logic behind the Fastfile's signing lanes, kept to Ruby's standard library so its tests run with any
# Ruby and no gems: `ruby ios/fastlane/test/signing_test.rb` (scripts/test-scripts runs it).
#
# A match repo, once decrypted, holds certificates as certs/<type>/<id>.cer (DER) and profiles as
# profiles/<type>/<name>.mobileprovision (a CMS-signed plist). Distribution certificates last a year, and a profile
# lasts no longer than the certificate it names.
require "openssl"
require "time"

module PillarSigning
  DAY = 24 * 60 * 60

  # One certificate or profile and when it expires.
  Item = Struct.new(:name, :expires_at)

  module_function

  # The certificate at path (DER, as match stores it, or PEM).
  def certificate(path)
    OpenSSL::X509::Certificate.new(File.binread(path))
  end

  # True when the certificate at path has expired or expires within days of now.
  def cert_expires_within?(path, days, now: Time.now.utc)
    certificate(path).not_after.utc <= now + (days * DAY)
  end

  # The profile's Name and ExpirationDate, read from the plist inside its CMS signature. The signature isn't
  # checked: match decrypted the file, and only the dates are read.
  def profile(path)
    cms = OpenSSL::PKCS7.new(File.binread(path))
    # verify with NOVERIFY and NOSIGS checks nothing; it only makes openssl fill in the signed content.
    cms.verify([], OpenSSL::X509::Store.new, nil, OpenSSL::PKCS7::NOVERIFY | OpenSSL::PKCS7::NOSIGS)
    plist = cms.data.to_s
    name = plist[%r{<key>Name</key>\s*<string>([^<]*)</string>}, 1]
    date = plist[%r{<key>ExpirationDate</key>\s*<date>([^<]*)</date>}, 1]
    raise ArgumentError, "#{File.basename(path)} has no Name or ExpirationDate" if name.nil? || date.nil?

    Item.new(name, Time.iso8601(date).utc)
  end

  # Every certificate and profile under a decrypted match repo, soonest to expire first.
  def items(root)
    certs = Dir[File.join(root, "certs", "*", "*.cer")].map do |path|
      cert = certificate(path)
      common_name = cert.subject.to_a.find { |key, _, _| key == "CN" }&.at(1)
      Item.new("#{common_name} (#{File.basename(path)})", cert.not_after.utc)
    end
    profiles = Dir[File.join(root, "profiles", "*", "*.mobileprovision")].map { |path| profile(path) }
    (certs + profiles).sort_by(&:expires_at)
  end

  # The items that have expired or expire within days of now.
  def expiring(items, days, now: Time.now.utc)
    deadline = now + (days * DAY)
    items.select { |item| item.expires_at <= deadline }
  end

  # One line per item: its name, its date and the whole days left (negative once expired).
  def line(item, now: Time.now.utc)
    left = ((item.expires_at - now) / DAY).floor
    "#{item.name}: expires #{item.expires_at.strftime('%Y-%m-%d')} (#{left} days)"
  end
end
