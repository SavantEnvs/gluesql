SELECT * FROM User u1
WHERE (
    SELECT u1.id = id FROM User
    WHERE id = 1
    LIMIT 1
);