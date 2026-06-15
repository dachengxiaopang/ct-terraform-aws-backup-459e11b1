variable "tags" {
  description = "Tags to apply to all resources"
  type        = map(string)
  default = {
    Environment = "edge-case-testing"
    Purpose     = "selection-edge-cases"
    ManagedBy   = "terraform"
  }
}
