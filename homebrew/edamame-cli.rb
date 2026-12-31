class EdamameCli < Formula
  desc "EDAMAME CLI interface to EDAMAME Posture service"
  homepage "https://edamame.tech"
  url "https://github.com/edamametechnologies/edamame_cli/releases/download/v2.4.2/edamame_cli-2.4.2-universal-apple-darwin"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  version "2.4.2"
  # The source code of EDAMAME CLI is licensed under the Apache License 2.0. The
  # distributed binaries also contain the EDAMAME core, which is distributed
  # under EDAMAME's terms: https://www.edamame.tech/terms-of-service/terms-of-service
  license all_of: ["Apache-2.0", :cannot_represent]

  resource "third-party-notices" do
    url "https://github.com/edamametechnologies/edamame_cli/releases/download/v2.4.2/third-party-notices-edamame_cli-2.4.2-universal-apple-darwin.txt"
    sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  end

  def install
    bin.install "edamame_cli-#{version}-universal-apple-darwin" => "edamame_cli"
    resource("third-party-notices").stage do
      doc.install Dir["third-party-notices-*.txt"].first => "third-party-notices.txt"
    end
  end

  test do
    system "#{bin}/edamame_cli", "--help"
  end
end



