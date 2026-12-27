# frozen_string_literal: true

# Released under the MIT License.
# Copyright, 2019-2026, by Samuel Williams.
# Copyright, 2023, by Genki Takiuchi.
# Copyright, 2025, by William T. Nelson.

module Protocol
	module HTTP
		module Body
			# The input stream is an IO-like object which contains the raw HTTP POST data. When applicable, its external encoding must be "ASCII-8BIT" and it must be opened in binary mode, for Ruby 1.9 compatibility. The input stream must respond to gets, each, read and rewind.
			class Stream
				# The default line separator, used by {gets}.
				NEWLINE = "\n"
				
				# Initialize the stream with the given input and output.
				#
				# @parameter input [Readable | Nil] The input stream.
				# @parameter output [Writable | Nil] The output stream.
				def initialize(input = nil, output = nil)
					@input = input
					@output = output
					
					if @output
						raise ArgumentError, "Non-writable output!" unless output.respond_to?(:write)
					end
					
					# Will hold remaining data in `#read`.
					@buffer = nil
					
					# Whether `@buffer` is a string the stream cut from a larger one, whose memory it can share: such a string is the stream's own, never frozen nor given to the caller, so it can be given memory of its own.
					@cut = false
					
					@closed = false
					@closed_read = false
				end
				
				# @attribute [Readable | Nil] The input stream.
				attr :input
				
				# @attribute [Writable | Nil] The output stream.
				attr :output
				
				# This provides a read-only interface for data, which is surprisingly tricky to implement correctly.
				module Reader
					# Read data from the underlying stream.
					#
					# If given a non-negative length, it will read at most that many bytes from the stream. If the stream is at EOF, it will return nil.
					#
					# If the length is not given, it will read all data until EOF, or return an empty string if the stream is already at EOF.
					#
					# If buffer is given, then the read data will be placed into buffer instead of a newly created String object.
					#
					# @parameter length [Integer] the amount of data to read
					# @parameter buffer [String] the buffer which will receive the data
					# @returns [String] a buffer containing the data
					def read(length = nil, buffer = nil)
						if length == 0
							return (buffer ? buffer.clear : String.new(encoding: Encoding::BINARY))
						end
						
						buffer ||= String.new(encoding: Encoding::BINARY)
						
						# Take any previously buffered data and replace it into the given buffer.
						if @buffer
							cut = @cut
							buffer.replace(@buffer)
							@buffer = nil
							@cut = false
						else
							buffer.clear
						end
						
						if length
							while buffer.bytesize < length and chunk = read_next
								buffer << chunk
							end
							
							buffer.force_encoding(Encoding::BINARY)
							
							if buffer.bytesize > length
								split(buffer, length)
							else
								# Leave what a split at `length` would: an empty string after an exact fit, and nothing after a shorter read, at the end of the stream:
								@buffer = buffer.byteslice(length, 0)
								
								unshare(buffer) if cut
							end
							
							if buffer.empty?
								return nil
							else
								return buffer
							end
						else
							while chunk = read_next
								buffer << chunk
							end
							
							return cut ? unshare(buffer) : buffer
						end
					end
					
					# Read some bytes from the stream.
					#
					# If the length is given, at most length bytes will be read. Otherwise, one chunk of data from the underlying stream will be read.
					#
					# Will avoid reading from the underlying stream if there is buffered data available.
					#
					# @parameter length [Integer] The maximum number of bytes to read.
					def read_partial(length = nil, buffer = nil)
						if @buffer
							# Unless it is divided below, what a previous read left is returned whole:
							unshare(@buffer) if @cut and !(length and @buffer.bytesize > length)
							
							if buffer
								buffer.replace(@buffer)
							else
								buffer = @buffer
							end
							@buffer = nil
							@cut = false
						else
							if chunk = read_next
								if buffer
									buffer.replace(chunk)
								else
									buffer = chunk
								end
							else
								buffer&.clear
								buffer = nil
							end
						end
						
						if buffer and length
							if buffer.bytesize > length
								buffer.force_encoding(Encoding::BINARY)
								
								split(buffer, length)
							end
						end
						
						return buffer
					end
					
					# Similar to {read_partial} but raises an `EOFError` if the stream is at EOF.
					#
					# @parameter length [Integer] The maximum number of bytes to read.
					# @parameter buffer [String] The buffer to read into.
					def readpartial(length, buffer = nil)
						read_partial(length, buffer) or raise EOFError, "End of file reached!"
					end
					
					# Iterate over each chunk of data from the input stream.
					#
					# @yields {|chunk| ...} Each chunk of data.
					def each(&block)
						return to_enum unless block_given?
						
						if @buffer
							# The caller may keep, or freeze, what is yielded, so it is no longer the stream's to change:
							if @cut
								unshare(@buffer)
								@cut = false
							end
							
							yield @buffer
							@buffer = nil
						end
						
						while chunk = read_next
							yield chunk
						end
					end
					
					# Read data from the stream without blocking if possible.
					#
					# @parameter length [Integer] The maximum number of bytes to read.
					# @parameter buffer [String | Nil] The buffer to read into.
					def read_nonblock(length, buffer = nil, exception: nil)
						cut = @cut
						
						@buffer ||= read_next
						chunk = nil
						
						unless @buffer
							buffer&.clear
							return
						end
						
						if @buffer.bytesize > length
							chunk = @buffer.byteslice(0, length)
							@buffer = @buffer.byteslice(length, @buffer.bytesize)
							@cut = true
						else
							chunk = @buffer
							@buffer = nil
							@cut = false
							
							unshare(chunk) if cut
						end
						
						if buffer
							buffer.replace(chunk)
						else
							buffer = chunk
						end
						
						return buffer
					end
					
					# Read data from the stream until encountering pattern.
					#
					# @parameter pattern [String] The pattern to match.
					# @parameter offset [Integer] The offset to start searching from.
					# @parameter chomp [Boolean] Whether to remove the pattern from the returned data.
					# @returns [String] The contents of the stream up until the pattern, which is consumed but not returned.
					def read_until(pattern, offset = 0, chomp: false)
						# We don't want to split on the pattern, so we subtract the size of the pattern.
						split_offset = pattern.bytesize - 1
						
						@buffer ||= read_next
						if @buffer.nil?
							# Without any buffered input, there is nothing to search for:
							return nil
						end
						
						until index = @buffer.index(pattern, offset)
							offset = @buffer.bytesize - split_offset
							
							offset = 0 if offset < 0
							
							if chunk = read_next
								@buffer << chunk
							else
								return nil
							end
						end
						
						return take(index+(chomp ? 0 : pattern.bytesize), index+pattern.bytesize)
					end
					
					# Read a single line from the stream.
					#
					# @parameter separator [String] The line separator, defaults to `\n`.
					# @parameter limit [Integer] The maximum number of bytes to read.
					# @parameter *options [Hash] Additional options, passed to {read_until}.
					def gets(separator = NEWLINE, limit = nil, chomp: false)
						# If the separator is an integer, it is actually the limit:
						if separator.is_a?(Integer)
							limit = separator
							separator = NEWLINE
						end
						
						# If no separator is given, this is the same as a read operation:
						if separator.nil?
							# I tried using `read(limit)` here but it will block until the limit is reached, which is not usually desirable behaviour.
							return read_partial(limit)
						end
						
						# We don't want to split on the separator, so we subtract the size of the separator:
						split_offset = separator.bytesize - 1
						
						@buffer ||= read_next
						return nil if @buffer.nil?
						
						offset = 0
						until index = @buffer.index(separator, offset)
							offset = @buffer.bytesize - split_offset
							offset = 0 if offset < 0
							
							# If we have gone past the limit, we are done:
							if limit and offset >= limit
								return take(limit, limit)
							end
							
							# Read more data:
							if chunk = read_next
								@buffer << chunk
							else
								# No more data could be read, return the remaining data:
								buffer = @buffer
								cut = @cut
								@buffer = nil
								@cut = false
								
								# Return nil for empty buffers, otherwise return the content:
								if buffer && !buffer.empty?
									return cut ? unshare(buffer) : buffer
								else
									return nil
								end
							end
						end
						
						if limit and index > limit
							return take(limit, limit)
						else
							return take(index+(chomp ? 0 : separator.bytesize), index+separator.bytesize)
						end
					end
					
					private
					
					# Keep the bytes of `buffer` after `length` for the next read, leaving the first `length` bytes in `buffer`.
					#
					# Each part is a string of its own size, unless the rest is the larger part: a slice of a string can keep the whole string alive, so a few bytes read from a large chunk would otherwise hold the whole chunk for as long as they are kept. The larger rest shares the memory of `buffer` instead, since copying it on every read would make reading a chunk in small pieces quadratic.
					#
					# @parameter buffer [String] The buffered data, longer than `length`, in binary encoding.
					# @parameter length [Integer] The number of bytes to leave in `buffer`.
					def split(buffer, length)
						if length * 2 < buffer.bytesize
							# The rest is the larger part, and shares the memory of `buffer` without being copied:
							@buffer = buffer.byteslice(length, buffer.bytesize)
							@cut = true
						else
							# The rest is the smaller part, and is copied without sharing the memory of `buffer`:
							@buffer = buffer.unpack1("a*", offset: length)
							@cut = false
						end
						
						# The bytes read are copied, so that `buffer` keeps none of the memory of the rest:
						buffer.replace(buffer.byteslice(0, length))
					end
					
					# Give a string the stream cut memory of its own, before it is returned whole.
					#
					# The rest kept by a read can be a slice of a much larger string, and cut again by later reads, so that a few bytes would keep the whole string alive. Appending nothing copies `string` only if it shares another string's memory. Strings the input gave are never passed here, since they are not the stream's to change.
					#
					# @parameter string [String] A string the stream cut, or the buffer it was replaced into.
					# @returns [String] The same string.
					def unshare(string)
						string << ""
						
						return string
					end
					
					# Take the first `size` bytes of the buffered data, for `read_until` and `gets`, keeping the bytes after `length` for the next read.
					#
					# Bytes that end before the end of the buffered data are copied by `byteslice`, at their own size. Bytes that reach its end share its memory instead, as they did before: that is a chunk the input gave, or data appended to, which can carry the capacity appending gave it. But a string the stream cut can be a slice of a much larger string, so when the bytes are all of it, it is given memory of its own first.
					#
					# @parameter size [Integer] The number of bytes to take.
					# @parameter length [Integer] The number of bytes to consume, at least `size`.
					# @returns [String] The bytes taken.
					def take(size, length)
						unshare(@buffer) if @cut and size == @buffer.bytesize
						
						# Freeze the buffer, as this enables us to use byteslice without generating a hidden copy:
						@buffer.freeze
						
						taken = @buffer.byteslice(0, size)
						@buffer = @buffer.byteslice(length, @buffer.bytesize)
						@cut = true
						
						return taken
					end
				end
				
				include Reader
				
				# Write data to the underlying stream.
				#
				# @parameter buffer [String] The data to write.
				# @raises [IOError] If the stream is not writable.
				# @returns [Integer] The number of bytes written.
				def write(buffer)
					if @output
						@output.write(buffer)
						return buffer.bytesize
					else
						raise IOError, "Stream is not writable, output has been closed!"
					end
				end
				
				# Write data to the stream using {write}.
				#
				# Provided for compatibility with IO-like objects.
				#
				# @parameter buffer [String] The data to write.
				# @parameter exception [Boolean] Whether to raise an exception if the write would block, currently ignored.
				# @returns [Integer] The number of bytes written.
				def write_nonblock(buffer, exception: nil)
					write(buffer)
				end
				
				# Write data to the stream using {write}.
				def << buffer
					write(buffer)
				end
				
				# Write lines to the stream.
				#
				# The current implementation buffers the lines and writes them in a single operation.
				#
				# @parameter arguments [Array(String)] The lines to write.
				# @parameter separator [String] The line separator, defaults to `\n`.
				def puts(*arguments, separator: NEWLINE)
					buffer = ::String.new
					
					arguments.each do |argument|
						buffer << argument << separator
					end
					
					write(buffer)
				end
				
				# Flush the output stream.
				#
				# This is currently a no-op.
				def flush
				end
				
				# Close the application-facing input body. This does not close the output body, which may continue to be written independently.
				#
				# If the input has not reached end-of-file, any remaining data is abandoned. The protocol implementation must ensure that unread data cannot interfere with subsequent exchanges. Depending on the protocol, it may discard the remaining data, terminate the current exchange, or make the connection non-reusable.
				#
				# Closing without an error represents orderly application-level abandonment, not a protocol failure.
				#
				# This method is idempotent. After the first call, subsequent calls have no effect.
				#
				# If, while processing the data that was read from this stream, an error is encountered, it should be passed to this method.
				#
				# @parameter error [Exception | Nil] The error that was encountered, if any.
				def close_read(error = nil)
					if input = @input
						@input = nil
						@closed_read = true
						@buffer = nil
						@cut = false
						
						input.close(error)
					end
				end
				
				# Close the application-facing output body. This does not close the input body, which may continue to be read independently.
				#
				# Closing without an error indicates that no more output will be produced. Previously written data remains part of the output and should be followed by a normal end-of-stream from the protocol implementation. If an error is provided, the protocol implementation may terminate the exchange instead.
				#
				# This method is idempotent. After the first call, subsequent calls have no effect.
				#
				# If, while generating the data that is written to this stream, an error is encountered, it should be passed to this method.
				#
				# @parameter error [Exception | Nil] The error that was encountered, if any.
				def close_write(error = nil)
					if output = @output
						@output = nil
						
						output.close_write(error)
					end
				end
				
				# Close the input and output bodies.
				#
				# Closing without an error represents orderly completion or abandonment of both application-facing directions, not cancellation. If the peer has not completed the exchange, the protocol implementation may need to terminate it without reporting an application error.
				#
				# Repeated calls are safe; each underlying direction will be closed at most once.
				#
				# @parameter error [Exception | Nil] The error that caused this stream to be closed, if any.
				def close(error = nil)
					self.close_read(error)
					self.close_write(error)
					
					return nil
				ensure
					@closed = true
				end
				
				# @returns [Boolean] Whether the stream has been closed.
				def closed?
					@closed
				end
				
				# Inspect the stream.
				#
				# @returns [String] a string representation of the stream.
				def inspect
					buffer_info = @buffer ? "#{@buffer.bytesize} bytes buffered" : "no buffer"
					
					status = []
					status << "closed" if @closed
					status << "read-closed" if @closed_read
					
					status_info = status.empty? ? "open" : status.join(", ")
					
					return "#<#{self.class} #{buffer_info}, #{status_info}>"
				end
				
				# @returns [Boolean] Whether there are any output chunks remaining.
				def empty?
					if @output
						return @output.empty?
					else
						return true
					end
				end
				
				private
				
				# Read the next chunk of data from the input stream.
				#
				# @returns [String] The next chunk of data.
				# @raises [IOError] If the input stream was explicitly closed.
				def read_next
					if @input
						return @input.read
					elsif @closed_read
						raise IOError, "Stream is not readable, input has been closed!"
					end
				end
			end
		end
	end
end
