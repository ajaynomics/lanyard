# Builds a zip with rubyzip, so a test needs no zip command.
module ZipTestHelper
  private
    def zip(path, folder, entry)
      Zip::File.open(path, create: true) do |archive|
        [ entry, *Dir.glob("#{entry}/**/*", base: folder) ].each { archive.add(it, File.join(folder, it)) }
      end
    end
end
