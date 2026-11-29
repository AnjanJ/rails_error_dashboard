# frozen_string_literal: true

# A source file for the source viewer specs. Nothing loads it.
#
# The specs point a frame at line 11, and the viewer shows five lines on
# each side: lines 6 to 16, numbered from 6. Lines 10 to 13 are one heredoc,
# which highlight.js colors as one string token across its line breaks.

# The heredoc:
SOURCE_VIEWER_FIXTURE = <<~TEXT
  the frame points at this line
  and the heredoc runs on
TEXT

SOURCE_VIEWER_FIXTURE.freeze
# The last line the viewer shows.
# Past the excerpt.
