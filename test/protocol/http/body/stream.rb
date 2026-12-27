# frozen_string_literal: true

# Released under the MIT License.
# Copyright, 2022-2026, by Samuel Williams.

require "protocol/http/body/stream"
require "protocol/http/body/buffered"
require "protocol/http/body/rewindable"
require "protocol/http/body/writable"
require "objspace"

describe Protocol::HTTP::Body::Stream do
	let(:input) {Protocol::HTTP::Body::Buffered.new(["Hello", "World"])}
	let(:output) {Protocol::HTTP::Body::Buffered.new}
	let(:stream) {subject.new(input, output)}
	
	def skip_unless_memory_measurable
		skip "ObjectSpace.memsize_of is specific to CRuby." unless RUBY_ENGINE == "ruby"
	end
	
	# The memory a string keeps alive: its own, and that of a string whose memory it shares.
	def retained(string)
		ObjectSpace.memsize_of(string) + ObjectSpace.reachable_objects_from(string).grep(String).sum{|shared| ObjectSpace.memsize_of(shared)}
	end
	
	# The strings whose memory the strings a stream keeps for its next read share.
	def shared(stream)
		ObjectSpace.reachable_objects_from(stream).grep(String).flat_map{|string| ObjectSpace.reachable_objects_from(string).grep(String)}
	end
	
	# The memory the strings a stream keeps for its next read keep alive.
	def held(stream)
		ObjectSpace.reachable_objects_from(stream).grep(String).sum{|string| retained(string)}
	end
	
	it "measures the memory a slice shares" do
		skip_unless_memory_measurable
		
		expect(retained(("x".b * 65536).byteslice(4, 65532))).to be > 65536
	end
	
	with "no input" do
		let(:input) {nil}
		
		it "should be empty" do
			expect(stream).to be(:empty?)
		end
		
		it "should read nothing" do
			expect(stream.read).to be == ""
		end
	end
	
	with "#empty?" do
		it "should be empty" do
			expect(stream).to be(:empty?)
		end
		
		with "no output" do
			let(:output) {nil}
			
			it "should be empty" do
				expect(stream).to be(:empty?)
			end
		end
	end
	
	with "#read" do
		it "should read from the input" do
			expect(stream.read(5)).to be == "Hello"
		end
		
		it "can handle zero-length read" do
			expect(stream.read(0)).to be == ""
		end
		
		it "returns a mutable string for zero-length read" do
			result = stream.read(0)
			expect(result).not.to be(:frozen?)
		end
		
		it "populates the buffer on zero-length read" do
			buffer = String.new
			result = stream.read(0, buffer)
			expect(result).to be == ""
			expect(result).to be_equal(buffer)
		end
		
		it "can read the entire input" do
			expect(stream.read).to be == "HelloWorld"
		end
		
		it "should read from the input into the given buffer" do
			buffer = String.new
			expect(stream.read(5, buffer)).to be == "Hello"
			expect(buffer).to be == "Hello"
			expect(stream.read(5, buffer)).to be == "World"
			expect(buffer).to be == "World"
			expect(stream.read(5, buffer)).to be == nil
			expect(buffer).to be == ""
		end
		
		it "can read partial input" do
			expect(stream.read(2)).to be == "He"
			expect(stream.read(2)).to be == "ll"
			expect(stream.read(2)).to be == "oW"
			expect(stream.read(2)).to be == "or"
			expect(stream.read(2)).to be == "ld"
			expect(stream.read(2)).to be == nil
		end
		
		it "reads into the given buffer in binary" do
			buffer = String.new(encoding: Encoding::UTF_8)
			expect(stream.read(5, buffer)).to be == "Hello"
			expect(buffer.encoding).to be == Encoding::BINARY
			expect(stream.read(3, buffer)).to be == "Wor"
			expect(buffer.encoding).to be == Encoding::BINARY
		end
		
		with "a chunk left by #read_until" do
			# A rewound body gives the chunks it read again, frozen:
			let(:input) do
				Protocol::HTTP::Body::Rewindable.new(Protocol::HTTP::Body::Buffered.new(["Hello World"])).tap do |body|
					body.read
					body.rewind
				end
			end
			
			it "reads part of it" do
				expect(stream.read_until("\n")).to be_nil
				expect(stream.read(5)).to be == "Hello"
				expect(stream.read).to be == " World"
			end
			
			it "reads all of it" do
				expect(stream.read_until("\n")).to be_nil
				
				result = stream.read
				expect(result).to be == "Hello World"
				expect(result).not.to be(:frozen?)
			end
			
			it "reads all of it with any reader" do
				readers = [
					->(reader){reader.read_partial},
					->(reader){reader.read_nonblock(100)},
					->(reader){reader.gets},
					->(reader){reader.each.first},
				]
				
				readers.each do |read|
					# The same chunk, rewound and frozen, for each reader:
					reader = subject.new(input.tap(&:rewind))
					expect(reader.read_until("\n")).to be_nil
					expect(read.call(reader)).to be == "Hello World"
				end
			end
			
			it "reads all of it with #read_until" do
				expect(stream.read_until("\n")).to be_nil
				
				result = stream.read_until("d")
				expect(result).to be == "Hello World"
				expect(result).not.to be(:frozen?)
			end
		end
		
		it "can read partial input into the given buffer" do
			buffer = String.new
			expect(stream.read(100, buffer)).to be == "HelloWorld"
			expect(buffer).to be == "HelloWorld"
			
			expect(stream.read(2, buffer)).to be == nil
			expect(buffer).to be == ""
		end
		
		with "chunks of distinct bytes" do
			# Every byte is distinct from its neighbours, so a byte out of order changes what is read:
			let(:data) {(0...300).map{|index| (index * 7 % 251).chr}.join.b}
			let(:chunks) {[data.byteslice(0, 100), data.byteslice(100, 1), data.byteslice(101, 199)]}
			let(:input) {Protocol::HTTP::Body::Buffered.new(chunks)}
			
			def read_all(length, buffer = nil)
				pieces = []
				while piece = stream.read(length, buffer)
					expect(piece.encoding).to be == Encoding::BINARY
					pieces << piece.dup
				end
				
				return pieces
			end
			
			it "reads one byte at a time" do
				expect(read_all(1)).to be == data.bytes.map(&:chr)
			end
			
			it "reads a chunk exactly" do
				expect(stream.read(100)).to be == chunks[0]
				expect(stream.read(1)).to be == chunks[1]
				expect(stream.read(199)).to be == chunks[2]
				expect(stream.read(1)).to be_nil
			end
			
			it "reads across chunks" do
				expect(stream.read(101)).to be == data.byteslice(0, 101)
				expect(stream.read(102)).to be == data.byteslice(101, 102)
				expect(stream.read(100)).to be == data.byteslice(203, 97)
				expect(stream.read(100)).to be_nil
			end
			
			it "reads most of a chunk, keeping less than half of it" do
				expect(stream.read(60)).to be == data.byteslice(0, 60)
				expect(stream.read(40)).to be == data.byteslice(60, 40)
				expect(stream.read(0)).to be == ""
				expect(stream.read).to be == data.byteslice(100, 200)
			end
			
			it "reads every length to the end of the stream" do
				[1, 2, 3, 49, 50, 51, 99, 100, 101, 299, 300, 301].each do |length|
					reader = subject.new(Protocol::HTTP::Body::Buffered.new(chunks))
					pieces = []
					while piece = reader.read(length)
						pieces << piece
					end
					
					expect(pieces.join).to be == data
					expect(pieces[0...-1].map(&:bytesize) - [length]).to be(:empty?)
					expect(pieces.last.bytesize).to be <= length
					expect(pieces.map(&:encoding).uniq).to be == [Encoding::BINARY]
				end
			end
			
			it "reads into the given buffer" do
				buffer = String.new(encoding: Encoding::UTF_8)
				expect(read_all(7, buffer).join).to be == data
				expect(buffer).to be == ""
			end
		end
		
		with "chunks larger than the reads" do
			let(:chunk) {"x".b * 65536}
			let(:input) {Protocol::HTTP::Body::Buffered.new([chunk, chunk])}
			
			it "keeps no more of a chunk than it reads" do
				skip_unless_memory_measurable
				
				[4, 4, 1000, 40000].each do |length|
					expect(retained(stream.read(length))).to be < length + 4096
					expect(retained(stream.read(length, String.new))).to be < length + 4096
				end
			end
			
			it "keeps the rest of a chunk for the next read without copying it" do
				skip_unless_memory_measurable
				
				# Copying the rest on every read would make reading a chunk in small pieces quadratic:
				stream.read(4)
				expect(ObjectSpace.reachable_objects_from(stream).grep(String).sum{|string| ObjectSpace.memsize_of(string)}).to be < 4096
				
				chunk = shared(stream)
				expect(chunk.size).to be == 1
				
				stream.read(4)
				stream.read(4, String.new)
				expect(shared(stream)).to be == chunk
				expect(shared(stream).first).to be_equal(chunk.first)
			end
			
			it "keeps the rest of a chunk for the next partial read without copying it" do
				skip_unless_memory_measurable
				
				stream.read_partial(4)
				chunk = shared(stream)
				expect(chunk.size).to be == 1
				
				stream.read_partial(4)
				stream.read_partial(4, String.new)
				expect(shared(stream).first).to be_equal(chunk.first)
			end
			
			it "keeps no more of a chunk than it leaves for the next read" do
				skip_unless_memory_measurable
				
				# Less than half the chunk is left, and copied:
				expect(stream.read(60000).bytesize).to be == 60000
				expect(held(stream)).to be < 5536 + 4096
				expect(retained(stream.read(5536))).to be < 5536 + 4096
			end
			
			it "keeps no more of a chunk than the rest it reads" do
				skip_unless_memory_measurable
				
				stream.read(4)
				stream.read(30000)
				
				# The rest of the first chunk, exactly:
				piece = stream.read(35532)
				expect(piece.bytesize).to be == 35532
				expect(retained(piece)).to be < piece.bytesize + 4096
				
				stream.read(4)
				
				# The rest of the stream:
				piece = stream.read(65536)
				expect(piece.bytesize).to be == 65532
				expect(retained(piece)).to be < piece.bytesize + 4096
			end
			
			it "keeps no more of a chunk than the rest it reads to the end" do
				skip_unless_memory_measurable
				
				stream.read(4)
				stream.read(65532)
				stream.read(4)
				
				# The rest of the second chunk, with no length:
				piece = stream.read
				expect(piece.bytesize).to be == 65532
				expect(retained(piece)).to be < piece.bytesize + 4096
			end
		end
	end
	
	with "#read_nonblock" do
		with "chunks larger than the reads" do
			let(:input) {Protocol::HTTP::Body::Buffered.new(["x".b * 65536])}
			
			it "keeps no more of a chunk than the rest it reads" do
				skip_unless_memory_measurable
				
				expect(retained(stream.read_nonblock(60000))).to be < 60000 + 4096
				
				piece = stream.read_nonblock(65536)
				expect(piece.bytesize).to be == 5536
				expect(retained(piece)).to be < piece.bytesize + 4096
			end
		end
		
		it "should read from the input" do
			expect(stream.read_nonblock(5)).to be == "Hello"
			expect(stream.read_nonblock(5)).to be == "World"
			expect(stream.read_nonblock(5)).to be == nil
		end
		
		it "should read from the input into the given buffer" do
			buffer = String.new
			expect(stream.read_nonblock(5, buffer)).to be == "Hello"
			expect(buffer).to be == "Hello"
			expect(stream.read_nonblock(5, buffer)).to be == "World"
			expect(buffer).to be == "World"
			expect(stream.read_nonblock(5, buffer)).to be == nil
			expect(buffer).to be == ""
		end
		
		it "can read input into the given buffer" do
			buffer = String.new
			expect(stream.read_nonblock(100, buffer)).to be == "Hello"
			expect(buffer).to be == "Hello"
			
			expect(stream.read_nonblock(100, buffer)).to be == "World"
			expect(buffer).to be == "World"
			
			expect(stream.read_nonblock(2, buffer)).to be == nil
			expect(buffer).to be == ""
		end
		
		it "can read partial input" do
			expect(stream.read_nonblock(2)).to be == "He"
			expect(stream.read_nonblock(2)).to be == "ll"
			expect(stream.read_nonblock(2)).to be == "o"
			expect(stream.read_nonblock(2)).to be == "Wo"
			expect(stream.read_nonblock(2)).to be == "rl"
			expect(stream.read_nonblock(2)).to be == "d"
			expect(stream.read_nonblock(2)).to be == nil
		end
	end
	
	with "#read_partial" do
		it "can read partial input" do
			expect(stream.read_partial(2)).to be == "He"
			expect(stream.read_partial(2)).to be == "ll"
			expect(stream.read_partial(2)).to be == "o"
			expect(stream.read_partial(2)).to be == "Wo"
			expect(stream.read_partial(2)).to be == "rl"
			expect(stream.read_partial(2)).to be == "d"
			expect(stream.read_partial(2)).to be == nil
		end
		
		it "can read partial input with buffer" do
			buffer = String.new
			expect(stream.read_partial(2, buffer)).to be == "He"
			expect(buffer).to be == "He"
			expect(stream.read_partial(2, buffer)).to be == "ll"
			expect(buffer).to be == "ll"
			expect(stream.read_partial(2, buffer)).to be == "o"
			expect(buffer).to be == "o"
			expect(stream.read_partial(2, buffer)).to be == "Wo"
			expect(buffer).to be == "Wo"
			expect(stream.read_partial(2, buffer)).to be == "rl"
			expect(buffer).to be == "rl"
			expect(stream.read_partial(2, buffer)).to be == "d"
			expect(buffer).to be == "d"
			expect(stream.read_partial(2, buffer)).to be == nil
			expect(buffer).to be == ""
		end
		
		with "chunks larger than the reads" do
			let(:chunk) {"x".b * 65536}
			let(:input) {Protocol::HTTP::Body::Buffered.new([chunk])}
			
			it "keeps no more of a chunk than it reads" do
				skip_unless_memory_measurable
				
				[4, 4, 1000, 20000].each do |length|
					expect(retained(stream.read_partial(length))).to be < length + 4096
					expect(retained(stream.read_partial(length, String.new))).to be < length + 4096
					expect(retained(stream.gets(nil, length))).to be < length + 4096
				end
			end
			
			it "keeps no more of a chunk than the rest it reads" do
				skip_unless_memory_measurable
				
				stream.read(4)
				
				piece = stream.read_partial(65536)
				expect(piece.bytesize).to be == 65532
				expect(retained(piece)).to be < piece.bytesize + 4096
			end
			
			it "keeps no more of a chunk than the rest it reads into the given buffer" do
				skip_unless_memory_measurable
				
				stream.read(4)
				
				buffer = String.new
				expect(stream.read_partial(65536, buffer)).to be_equal(buffer)
				expect(buffer.bytesize).to be == 65532
				expect(retained(buffer)).to be < buffer.bytesize + 4096
			end
			
			it "reads the rest of a chunk in order" do
				data = (0...65536).map{|index| (index * 7 % 251).chr}.join.b
				reader = subject.new(Protocol::HTTP::Body::Buffered.new([data]))
				
				expect(reader.read_partial(1)).to be == data.byteslice(0, 1)
				expect(reader.read_partial(40000)).to be == data.byteslice(1, 40000)
				expect(reader.read_partial(65536)).to be == data.byteslice(40001, 25535)
				expect(reader.read_partial(1)).to be_nil
			end
		end
	end
	
	with "#readpartial" do
		it "can read partial input" do
			expect(stream.readpartial(20)).to be == "Hello"
			expect(stream.readpartial(20)).to be == "World"
			expect{stream.readpartial(20)}.to raise_exception(EOFError)
		end
		
		it "can read partial input with buffer" do
			buffer = String.new
			expect(stream.readpartial(20, buffer)).to be == "Hello"
			expect(buffer).to be == "Hello"
			expect(stream.readpartial(20, buffer)).to be == "World"
			expect(buffer).to be == "World"
			expect{stream.readpartial(20, buffer)}.to raise_exception(EOFError)
			expect(buffer).to be == ""
		end
	end
	
	with "#each" do
		it "can iterate over input" do
			chunks = []
			
			stream.each do |chunk|
				chunks << chunk
			end
			
			expect(chunks).to be == ["Hello", "World"]
		end
		
		it "can iterate over input with buffer" do
			expect(stream.read(2)).to be == "He"
			
			chunks = []
			
			stream.each do |chunk|
				chunks << chunk
			end
			
			expect(chunks).to be == ["llo", "World"]
		end
		
		it "can return an enumerator" do
			expect(stream.each.to_a).to be == ["Hello", "World"]
		end
		
		with "a rewound body" do
			# A rewound body gives the chunks it read again, frozen:
			let(:input) do
				Protocol::HTTP::Body::Rewindable.new(Protocol::HTTP::Body::Buffered.new(["Hello", "World", "Again"])).tap do |body|
					3.times{body.read}
				end
			end
			
			it "reads the rest of a chunk after the caller froze what each yielded" do
				readers = [
					->(reader){reader.read_partial},
					->(reader){reader.read_nonblock(100)},
					->(reader){reader.each.first},
					->(reader){reader.read(3)},
				]
				
				readers.each do |read|
					input.rewind
					reader = subject.new(input)
					
					expect(reader.read_nonblock(2)).to be == "He"
					reader.each{|chunk| chunk.freeze; break}
					expect(read.call(reader)).to be == "llo"
				end
			end
			
			it "reads a chunk whole after the rest of a chunk was read whole" do
				takers = [
					[->(reader){reader.read_partial}, "World"],
					[->(reader){reader.read_nonblock(100)}, "World"],
					[->(reader){reader.each{|chunk| break if chunk == "World"}}, "Again"],
				]
				
				takers.each do |take, chunk|
					input.rewind
					reader = subject.new(input)
					
					expect(reader.read_nonblock(2)).to be == "He"
					take.call(reader)
					expect(reader.read_nonblock(100)).to be == chunk
				end
			end
		end
		
		
		with "chunks larger than the reads" do
			let(:input) {Protocol::HTTP::Body::Buffered.new(["x".b * 65536])}
			
			it "keeps no more of a chunk than the rest it yields" do
				skip_unless_memory_measurable
				
				stream.read(4)
				
				piece = stream.each.first
				expect(piece.bytesize).to be == 65532
				expect(retained(piece)).to be < piece.bytesize + 4096
			end
		end
	end
	
	with "#read_until" do
		it "can read until a pattern is encountered" do
			expect(stream.read_until("o")).to be == "Hello"
			expect(stream.read_until("d")).to be == "World"
		end
		
		it "can read until a pattern which isn't encountered" do
			expect(stream.read_until("X")).to be_nil
		end
		
		with "empty input" do
			let(:input) {Protocol::HTTP::Body::Buffered.new}
			
			it "returns nil" do
				expect(stream.read_until("X")).to be_nil
			end
		end
		
		with "a chunk of lines" do
			let(:input) {Protocol::HTTP::Body::Buffered.new(["a".b * 65000 + "\n" + "b".b * 535 + "\n"])}
			
			it "keeps no more of the chunk than the last line" do
				skip_unless_memory_measurable
				
				expect(stream.read_until("\n").bytesize).to be == 65001
				
				line = stream.read_until("\n")
				expect(line).to be == "b" * 535 + "\n"
				expect(retained(line)).to be < line.bytesize + 4096
			end
			
			it "keeps no more of the chunk than the last line, without its separator" do
				skip_unless_memory_measurable
				
				stream.read_until("\n")
				
				line = stream.read_until("\n", chomp: true)
				expect(line).to be == "b" * 535
				expect(retained(line)).to be < line.bytesize + 4096
			end
		end
	end
	
	with "#gets" do
		let(:input) {Protocol::HTTP::Body::Buffered.new(["Hello\nWorld\n"])}
		
		it "can read lines" do
			expect(stream.gets).to be == "Hello\n"
			expect(stream.gets).to be == "World\n"
			expect(stream.gets).to be == nil
		end
		
		it "can read up until the limit" do
			expect(stream.gets("X", 2)).to be == "He"
		end
		
		it "can read lines with limit" do
			expect(stream.gets(2)).to be == "He"
			expect(stream.gets(6)).to be == "llo\n"
			expect(stream.gets(2)).to be == "Wo"
			expect(stream.gets(6)).to be == "rld\n"
			expect(stream.gets(2)).to be == nil
		end
		
		it "can read lines and chomp separators" do
			expect(stream.gets(chomp: true)).to be == "Hello"
			expect(stream.gets(chomp: true)).to be == "World"
			expect(stream.gets(chomp: true)).to be == nil
		end
		
		it "can read without separator" do
			expect(stream.gets(nil, 4)).to be == "Hell"
			expect(stream.gets(nil, 4)).to be == "o\nWo"
			expect(stream.gets(nil, 4)).to be == "rld\n"
			expect(stream.gets(nil, 4)).to be == nil
		end
		
		with "chunks larger than the reads" do
			let(:input) {Protocol::HTTP::Body::Buffered.new(["x".b * 65536])}
			
			it "keeps no more of a chunk than the rest it reads up to the limit" do
				skip_unless_memory_measurable
				
				stream.read(4)
				
				piece = stream.gets(65532)
				expect(piece.bytesize).to be == 65532
				expect(retained(piece)).to be < piece.bytesize + 4096
			end
			
			it "keeps no more of a chunk than the rest it reads to the end" do
				skip_unless_memory_measurable
				
				stream.read(4)
				
				# No separator follows, so the rest of the chunk is returned whole:
				piece = stream.gets
				expect(piece.bytesize).to be == 65532
				expect(retained(piece)).to be < piece.bytesize + 4096
			end
		end
		
		with "a rewound body" do
			# A rewound body gives the chunks it read again, frozen:
			let(:input) do
				Protocol::HTTP::Body::Rewindable.new(Protocol::HTTP::Body::Buffered.new(["abc", "de", "f\n"])).tap do |body|
					3.times{body.read}
					body.rewind
				end
			end
			
			it "reads a line across chunks after a read that ends on a chunk" do
				expect(stream.read(3)).to be == "abc"
				expect(stream.gets).to be == "def\n"
			end
			
			it "reads to the end again after reading to the end and rewinding" do
				finishers = [
					->(reader){reader.read(100)},
					->(reader){reader.read},
					->(reader){reader.gets},
				]
				
				finishers.each do |finish|
					# No separator, so that `gets` reads to the end of the stream:
					body = Protocol::HTTP::Body::Rewindable.new(Protocol::HTTP::Body::Buffered.new(["abcdef"]))
					reader = subject.new(body)
					
					expect(reader.read(1)).to be == "a"
					finish.call(reader)
					
					# The body gives its chunk again, frozen:
					body.rewind
					expect(reader.gets).to be == "abcdef"
				end
			end
		end
		
		with "a body that gives its own strings" do
			let(:chunk) {String.new("Hello\n")}
			let(:input) {Protocol::HTTP::Body::Writable.new.tap{|body| body.write(chunk); body.close_write}}
			
			it "returns a line of its own" do
				expect(stream.read_until("X")).to be_nil
				
				line = stream.gets
				expect(line).to be == "Hello\n"
				expect(line).not.to be_equal(chunk)
				expect(chunk).to be(:frozen?)
			end
		end
		
		with "a chunk of lines" do
			let(:input) {Protocol::HTTP::Body::Buffered.new(["a".b * 65000 + "\n" + "b".b * 535 + "\n"])}
			
			it "keeps the rest of the chunk for the next line without copying it" do
				skip_unless_memory_measurable
				
				# Copying the rest on every line would make reading a chunk of many lines quadratic:
				stream.gets("a")
				chunk = shared(stream)
				expect(chunk.size).to be == 1
				
				stream.gets("a")
				stream.gets("a")
				expect(shared(stream).first).to be_equal(chunk.first)
			end
			
			it "keeps no more of the chunk than the last line" do
				skip_unless_memory_measurable
				
				expect(stream.gets.bytesize).to be == 65001
				
				line = stream.gets
				expect(line).to be == "b" * 535 + "\n"
				expect(retained(line)).to be < line.bytesize + 4096
				expect(stream.gets).to be_nil
			end
		end
		
		with "several chunks" do
			let(:input) {Protocol::HTTP::Body::Buffered.new(["Hello ", "World\n"])}
			
			it "can read lines" do
				expect(stream.gets).to be == "Hello World\n"
				expect(stream.gets).to be == nil
			end
		end
		
		with "incomplete line at the end" do
			let(:input) {Protocol::HTTP::Body::Buffered.new(["Hello\nWorld"])}
			
			it "returns the remaining buffer when there is no more data to read" do
				expect(stream.gets).to be == "Hello\n"
				expect(stream.gets).to be == "World"
				expect(stream.gets).to be == nil
			end
		end
	end
	
	with "#close_read" do
		it "should close the input" do
			stream.read(1)
			stream.close_read
			expect{stream.read(1)}.to raise_exception(IOError)
		end
	end
	
	with "#write" do
		it "should write to the output" do
			expect(stream.write("Hello")).to be == 5
			expect(stream.write("World")).to be == 5
			
			expect(output.chunks).to be == ["Hello", "World"]
		end
	end
	
	with "#<<" do
		it "should write to the output" do
			stream << "Hello"
			stream << "World"
			
			expect(output.chunks).to be == ["Hello", "World"]
		end
	end
	
	with "#write_nonblock" do
		it "should write to the output" do
			stream.write_nonblock("Hello")
			stream.write_nonblock("World")
			
			expect(output.chunks).to be == ["Hello", "World"]
		end
	end
	
	with "#puts" do
		it "should write lines to the output" do
			stream.puts("Hello", "World")
			stream.puts("Goodbye")
			
			expect(output.chunks).to be == ["Hello\nWorld\n", "Goodbye\n"]
		end
	end
	
	with "#close_write" do
		it "should close the input" do
			stream.close_write
			expect{stream.write("X")}.to raise_exception(IOError)
		end
	end
	
	with "#flush" do
		it "can be flushed" do	
			# For streams, this is a no-op since buffering is handled by the output body.
			stream.flush
		end
	end
	
	with "#close" do
		it "can can be closed" do
			stream.close
			expect(stream).to be(:closed?)
		end
		
		it "can be closed multiple times" do
			stream.close
			stream.close
			expect(stream).to be(:closed?)
		end
	end
	
	with "IO.copy_stream" do
		let(:output) {StringIO.new}
		
		it "can copy input to output" do
			::IO.copy_stream(stream, output)
			
			expect(output.string).to be == "HelloWorld"
		end
	end
end
