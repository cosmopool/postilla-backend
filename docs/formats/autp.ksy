meta:
  id: autp
  title: PUT /authors/<id> request
  endian: be
  imports:
    - postilla_str
doc: |
  Creates the author in the path, or corrects its name. The id is in the path, not the body.
  The server also rejects with 400, beyond what this file checks: a name that isn't UTF-8 or
  is empty, and any byte after it. See specification.md, `PUT /authors/<id>`, `PUT /genres/<id>`,
  `PUT /tags/<id>`.
doc-ref: ../specification.md
seq:
  - id: magic
    contents: AUTP
  - id: version
    type: u1
    valid: 1
  - id: name
    type: postilla_str
    doc: Author name
