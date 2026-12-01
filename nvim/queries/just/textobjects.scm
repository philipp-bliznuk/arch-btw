; Source: https://github.com/casey/tree-sitter-just/blob/5685543a6e64f66335e25518c9ae8ffa1dae3d01/queries/just/textobjects.scm
; Patterns unchanged, header replaced. Vendored because neither
; nvim-treesitter-textobjects nor arborist ships a textobjects query for just.
; License: Apache-2.0, see LICENSE in this directory (upstream manifests say MIT).

(recipe
  (recipe_body) @function.inner) @function.outer

(parameters
  ((_) @parameter.inner . ","? @parameter.outer)) @parameter.outer

(dependency_expression
  (_) @parameter.inner) @parameter.outer

(function_call
  arguments: (sequence
    (expression) @parameter.inner) @parameter.outer) @function.outer

(comment) @comment.outer
