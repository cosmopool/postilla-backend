meta:
  id: gnrp
  title: PUT /genres/<id> request
  endian: be
  imports:
    - postilla_str
doc: |
  Creates the genre in the path, or updates its names. The id is in the path, not the body.
  The server also rejects with 400, beyond what this file checks: a name that isn't UTF-8 or
  is empty, and any byte after the last. See specification.md, `PUT /authors/<id>`,
  `PUT /genres/<id>`, `PUT /tags/<id>`.
doc-ref: ../specification.md
seq:
  - id: magic
    contents: GNRP
  - id: version
    type: u1
    valid: 1
  - id: it
    type: postilla_str
    doc: Italian name
  - id: pt_br
    type: postilla_str
    doc: Brazilian Portuguese name
  - id: en
    type: postilla_str
    doc: English name
