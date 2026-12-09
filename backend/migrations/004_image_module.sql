-- El módulo de imagen no estaba entre los tipos permitidos: las escrituras con imagen fallaban
ALTER TABLE note_modules DROP CONSTRAINT note_modules_type_check;
ALTER TABLE note_modules ADD CONSTRAINT note_modules_type_check
  CHECK (type IN ('text', 'heading', 'code', 'checklist', 'quote', 'image'));
