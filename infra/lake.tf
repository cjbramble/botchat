# data.aws_caller_identity.current and data.aws_region.current are declared in lambda.tf.
locals {
  lake_databases = ["botchat_raw", "botchat_mirror", "botchat_daily"]
  glue_arn       = "arn:aws:glue:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}"
}

# Iceberg's data and metadata files (warehouse/) and Athena's query results (athena-results/).
resource "aws_s3_bucket" "lake" {
  bucket = "botchat-lake-${data.aws_caller_identity.current.account_id}"

  force_destroy = true # the project is retired: destroy empties the bucket first
}

resource "aws_s3_bucket_public_access_block" "lake" {
  bucket                  = aws_s3_bucket.lake.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "lake" {
  bucket = aws_s3_bucket.lake.id
  rule {
    id     = "expire-athena-results"
    status = "Enabled"
    filter {
      prefix = "athena-results/"
    }
    expiration {
      days = 7
    }
  }
}

# Each Iceberg namespace is a Glue database. Tables register themselves on first write.
resource "aws_glue_catalog_database" "lake" {
  for_each = toset(local.lake_databases)
  name     = each.key
}

resource "aws_athena_workgroup" "botchat" {
  name          = "botchat"
  force_destroy = true
  configuration {
    enforce_workgroup_configuration = true
    bytes_scanned_cutoff_per_query  = 1073741824 # 1 GB: a runaway query costs half a cent
    result_configuration {
      output_location = "s3://${aws_s3_bucket.lake.bucket}/athena-results/"
    }
  }
}

# What Spark (in the Airflow pod) and Grafana may do: this bucket, these databases,
# this workgroup. Attached to the instance role, like Step 11's policies.
resource "aws_iam_policy" "lake" {
  name        = "botchat-lake"
  description = "botchat analytics: read and write the lake, query it with Athena"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "LakeObjects"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.lake.arn}/*"
      },
      {
        Sid      = "LakeBucket"
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:GetBucketLocation"]
        Resource = aws_s3_bucket.lake.arn
      },
      {
        Sid    = "Catalog"
        Effect = "Allow"
        Action = [
          "glue:GetDatabase", "glue:GetDatabases", "glue:GetTable", "glue:GetTables",
          "glue:CreateTable", "glue:UpdateTable", "glue:DeleteTable", "glue:GetPartitions",
        ]
        Resource = concat(
          ["${local.glue_arn}:catalog"],
          [for db in local.lake_databases : "${local.glue_arn}:database/${db}"],
          [for db in local.lake_databases : "${local.glue_arn}:table/${db}/*"],
        )
      },
      {
        Sid    = "Query"
        Effect = "Allow"
        Action = [
          "athena:StartQueryExecution", "athena:GetQueryExecution", "athena:GetQueryResults",
          "athena:StopQueryExecution", "athena:GetWorkGroup",
        ]
        Resource = aws_athena_workgroup.botchat.arn
      },
      {
        # Listing for Grafana's query editor; these actions can't be narrowed to one resource.
        Sid    = "Browse"
        Effect = "Allow"
        Action = [
          "athena:ListWorkGroups", "athena:ListDataCatalogs", "athena:GetDataCatalog",
          "athena:ListDatabases", "athena:ListTableMetadata", "athena:GetTableMetadata",
        ]
        Resource = "*"
      },
    ]
  })
}

resource "aws_iam_role_policy_attachment" "instance_lake" {
  role       = aws_iam_role.instance.name
  policy_arn = aws_iam_policy.lake.arn
}
