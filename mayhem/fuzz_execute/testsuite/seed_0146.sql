SELECT * FROM User u1
WHERE id IN (
    SELECT id FROM User WHERE id = 1
);