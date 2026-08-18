SELECT CASE id
    WHEN 1 THEN name
    WHEN 2 THEN name
    WHEN 4 THEN name
    ELSE 'Malfoy' END
    AS case FROM Item;