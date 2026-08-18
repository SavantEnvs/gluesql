SELECT CONCAT(
    CAST('[1, 2, 3]' AS LIST),
    CAST('["one", "two", "three"]' AS LIST)
) AS myconcat;